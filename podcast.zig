const std = @import("std");
const dvui = @import("dvui");
const Backend = dvui.backend;

const sqlite = @import("sqlite");

pub const c = @import("c");

// when set to true:
// - looks for url-{hash}.xml file instead of fetching feed from network
// - doesn't download episodes
const DEBUG = false;

const db_name = "podcast-db.sqlite3";
var g_db: ?sqlite.Db = null;

var g_quit = false;

var g_win: *dvui.Window = undefined;
var g_podcast_id_on_right: usize = 0;

// protected by bgtask_mutex
var bgtask_mutex: std.Io.Mutex = .init;
var bgtask_condition: std.Io.Condition = .init;
var bgtasks: std.array_list.Managed(Task) = undefined;

// To be a dvui App:
// * declare "dvui_app"
// * expose the backend's main function
// * use the backend's log function
pub const dvui_app: dvui.App = .{
    .config = .{
        .options = .{
            .size = .{ .w = 800.0, .h = 600.0 },
            .min_size = .{ .w = 250.0, .h = 350.0 },
            .title = "Podcast",
            .org = "dvui",
            .app = "Podcast",
        },
    },
    .frameFn = appFrame,
    .initFn = appInit,
    .deinitFn = appDeinit,
};
pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
pub const std_options: std.Options = .{
    .logFn = dvui.App.logFn,
};

var orig_content_scale: f32 = 1.0;
var gpa: std.mem.Allocator = undefined;

// Runs before the first frame, after backend and dvui.Window.init()
// - runs between win.begin()/win.end()
pub fn appInit(win: *dvui.Window) !void {
    g_win = win;
    orig_content_scale = win.content_scale;
    gpa = win.gpa;

    try dbInit(win.arena());

    if (!Backend.c.SDL_InitSubSystem(Backend.c.SDL_INIT_AUDIO)) {
        std.debug.print("Couldn't initialize SDL audio: {s}\n", .{Backend.c.SDL_GetError()});
        return error.BackendError;
    }

    // On my phone we need this otherwise the audio buffer is very tiny and hard to fill reliably
    _ = Backend.c.SDL_SetHint(Backend.c.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "4096");

    audio_device = Backend.c.SDL_OpenAudioDeviceStream(Backend.c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, null, audio_callback, null) orelse {
        std.debug.print("SDL_OpenAudioDevice error: {s}\n", .{Backend.c.SDL_GetError()});
        return error.BackendError;
    };

    var sample_frames: c_int = undefined;
    _ = Backend.c.SDL_GetAudioDeviceFormat(Backend.c.SDL_GetAudioStreamDevice(audio_device), &audio_spec, &sample_frames);

    std.debug.print("audio spec: {} samples {d}\n", .{ audio_spec, sample_frames });

    channel_str = switch (audio_spec.channels) {
        1 => "mono",
        2 => "stereo",
        else => {
            std.debug.print("TODO: support {d} channel audio\n", .{audio_spec.channels});
            return error.TOO_MANY_CHANNELS;
        },
    };

    spec_str = switch (audio_spec.format) {
        Backend.c.SDL_AUDIO_S16 => "s16",
        else => {
            std.debug.print("TODO: support {d} format audio\n", .{audio_spec.format});
            return error.UNKNOWN_FORMAT;
        },
    };

    std.debug.print("spec_str: {s} channel_str {s}\n", .{ spec_str, channel_str });

    const pt = try std.Thread.spawn(.{}, playback_thread, .{});
    pt.detach();

    bgtasks = std.array_list.Managed(Task).init(gpa);

    // FIXME
    //const bgt = try std.Thread.spawn(.{}, bg_thread, .{});
    //bgt.detach();
}

// Run as app is shutting down before dvui.Window.deinit()
pub fn appDeinit(_: *dvui.Window) void {
    audio_mutex.lockUncancelable(dvui.io);
    pause();
    audio_mutex.unlock(dvui.io);

    // TODO: do we need to clean up the playback_thread or the bg_thread?

    Backend.c.SDL_DestroyAudioStream(audio_device);
}

pub fn appFrame() !dvui.App.Result {
    try mainGui();

    return .ok;
}

const Task = struct {
    kind: enum {
        update_feed,
        download_episode,
    },
    rowid: u32,
    cancel: bool = false,
};

const Episode = struct {
    const query_base = "SELECT rowid, podcast_id, title, description, enclosure_url, position, duration, pubDate FROM episode";
    const query_one = query_base ++ " WHERE rowid = ?";
    const query_all = query_base ++ " WHERE podcast_id = ? ORDER BY pubDate DESC";
    rowid: usize,
    podcast_id: usize,
    title: []const u8,
    description: []const u8,
    enclosure_url: []const u8,
    position: f64,
    duration: f64,
    pubDate: usize,
};

fn dbErrorCallafter(id: dvui.Id, response: dvui.enums.DialogResponse) dvui.Error!void {
    _ = id;
    _ = response;
    g_quit = true;
}

fn dbError(comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "fmt.bufPrint error";

    dvui.dialog(@src(), .{}, .{ .window = g_win, .title = "DB Error", .message = msg, .callafterFn = dbErrorCallafter });
}

fn dbRow(arena: std.mem.Allocator, comptime query: []const u8, comptime return_type: type, values: anytype) !?return_type {
    if (g_db) |*db| {
        var stmt = db.prepare(query) catch {
            try dbError("{any}\n\npreparing statement:\n\n{s}", .{ db.getDetailedError(), query });
            return error.DB_ERROR;
        };
        defer stmt.deinit();

        const row = stmt.oneAlloc(return_type, arena, .{}, values) catch {
            try dbError("{any}\n\nexecuting statement:\n\n{s}", .{ db.getDetailedError(), query });
            return error.DB_ERROR;
        };

        return row;
    }

    return null;
}

fn dbInit(arena: std.mem.Allocator) !void {
    g_db = sqlite.Db.init(.{
        .mode = sqlite.Db.Mode{ .File = db_name },
        .open_flags = .{
            .write = true,
            .create = true,
        },
    }) catch |err| {
        try dbError("Can't open/create db:\n{s}\n{}", .{ db_name, err });
        return error.DB_ERROR;
    };

    _ = try dbRow(arena, "CREATE TABLE IF NOT EXISTS 'schema' (version INTEGER)", u8, .{});

    if (try dbRow(arena, "SELECT version FROM schema", u32, .{})) |version| {
        if (version != 1) {
            try dbError("{s}\n\nbad schema version: {d}", .{ db_name, version });
            return error.DB_ERROR;
        }
    } else {
        // new database
        _ = try dbRow(arena, "INSERT INTO schema (version) VALUES (1)", u8, .{});
        _ = try dbRow(arena, "CREATE TABLE podcast (url TEXT, title TEXT, description TEXT, copyright TEXT, pubDate INTEGER, lastBuildDate TEXT, link TEXT, image_url TEXT, speed REAL)", u8, .{});
        _ = try dbRow(arena, "CREATE TABLE episode (podcast_id INTEGER, visible INTEGER DEFAULT 1, guid TEXT, title TEXT, description TEXT, pubDate INTEGER, enclosure_url TEXT, position REAL, duration REAL)", u8, .{});
        _ = try dbRow(arena, "CREATE TABLE player (episode_id INTEGER)", u8, .{});
        _ = try dbRow(arena, "INSERT INTO player (episode_id) values (0)", u8, .{});
    }
}

pub fn getContent(xpathCtx: *c.xmlXPathContext, node_name: [:0]const u8, attr_name: ?[:0]const u8) ?[]u8 {
    const xpathObj = c.xmlXPathEval(node_name.ptr, xpathCtx);
    defer c.xmlXPathFreeObject(xpathObj);
    if (xpathObj.*.nodesetval.*.nodeNr >= 1) {
        if (attr_name) |attr| {
            const data = c.xmlGetProp(xpathObj.*.nodesetval.*.nodeTab[0], attr.ptr);
            return std.mem.sliceTo(data, 0);
        } else {
            return std.mem.sliceTo(xpathObj.*.nodesetval.*.nodeTab[0].*.children.*.content, 0);
        }
    }

    return null;
}

fn tryCurl(code: c.CURLcode) !void {
    if (code != c.CURLE_OK)
        return errorFromCurl(code);
}

fn errorFromCurl(code: c.CURLcode) !void {
    return switch (code) {
        c.CURLE_UNSUPPORTED_PROTOCOL => error.UnsupportedProtocol,
        c.CURLE_FAILED_INIT => error.FailedInit,
        c.CURLE_URL_MALFORMAT => error.UrlMalformat,
        c.CURLE_NOT_BUILT_IN => error.NotBuiltIn,
        c.CURLE_COULDNT_RESOLVE_PROXY => error.CouldntResolveProxy,
        c.CURLE_COULDNT_RESOLVE_HOST => error.CouldntResolveHost,
        c.CURLE_COULDNT_CONNECT => error.CounldntConnect,
        c.CURLE_WEIRD_SERVER_REPLY => error.WeirdServerReply,
        c.CURLE_REMOTE_ACCESS_DENIED => error.RemoteAccessDenied,
        c.CURLE_FTP_ACCEPT_FAILED => error.FtpAcceptFailed,
        c.CURLE_FTP_WEIRD_PASS_REPLY => error.FtpWeirdPassReply,
        c.CURLE_FTP_ACCEPT_TIMEOUT => error.FtpAcceptTimeout,
        c.CURLE_FTP_WEIRD_PASV_REPLY => error.FtpWeirdPasvReply,
        c.CURLE_FTP_WEIRD_227_FORMAT => error.FtpWeird227Format,
        c.CURLE_FTP_CANT_GET_HOST => error.FtpCantGetHost,
        c.CURLE_HTTP2 => error.Http2,
        c.CURLE_FTP_COULDNT_SET_TYPE => error.FtpCouldntSetType,
        c.CURLE_PARTIAL_FILE => error.PartialFile,
        c.CURLE_FTP_COULDNT_RETR_FILE => error.FtpCouldntRetrFile,
        c.CURLE_OBSOLETE20 => error.Obsolete20,
        c.CURLE_QUOTE_ERROR => error.QuoteError,
        c.CURLE_HTTP_RETURNED_ERROR => error.HttpReturnedError,
        c.CURLE_WRITE_ERROR => error.WriteError,
        c.CURLE_OBSOLETE24 => error.Obsolete24,
        c.CURLE_UPLOAD_FAILED => error.UploadFailed,
        c.CURLE_READ_ERROR => error.ReadError,
        c.CURLE_OUT_OF_MEMORY => error.OutOfMemory,
        c.CURLE_OPERATION_TIMEDOUT => error.OperationTimeout,
        c.CURLE_OBSOLETE29 => error.Obsolete29,
        c.CURLE_FTP_PORT_FAILED => error.FtpPortFailed,
        c.CURLE_FTP_COULDNT_USE_REST => error.FtpCouldntUseRest,
        c.CURLE_OBSOLETE32 => error.Obsolete32,
        c.CURLE_RANGE_ERROR => error.RangeError,
        c.CURLE_HTTP_POST_ERROR => error.HttpPostError,
        c.CURLE_SSL_CONNECT_ERROR => error.SslConnectError,
        c.CURLE_BAD_DOWNLOAD_RESUME => error.BadDownloadResume,
        c.CURLE_FILE_COULDNT_READ_FILE => error.FileCouldntReadFile,
        c.CURLE_LDAP_CANNOT_BIND => error.LdapCannotBind,
        c.CURLE_LDAP_SEARCH_FAILED => error.LdapSearchFailed,
        c.CURLE_OBSOLETE40 => error.Obsolete40,
        c.CURLE_FUNCTION_NOT_FOUND => error.FunctionNotFound,
        c.CURLE_ABORTED_BY_CALLBACK => error.AbortByCallback,
        c.CURLE_BAD_FUNCTION_ARGUMENT => error.BadFunctionArgument,
        c.CURLE_OBSOLETE44 => error.Obsolete44,
        c.CURLE_INTERFACE_FAILED => error.InterfaceFailed,
        c.CURLE_OBSOLETE46 => error.Obsolete46,
        c.CURLE_TOO_MANY_REDIRECTS => error.TooManyRedirects,
        c.CURLE_UNKNOWN_OPTION => error.UnknownOption,
        c.CURLE_SETOPT_OPTION_SYNTAX => error.SetoptOptionSyntax,
        c.CURLE_OBSOLETE50 => error.Obsolete50,
        c.CURLE_OBSOLETE51 => error.Obsolete51,
        c.CURLE_GOT_NOTHING => error.GotNothing,
        c.CURLE_SSL_ENGINE_NOTFOUND => error.SslEngineNotfound,
        c.CURLE_SSL_ENGINE_SETFAILED => error.SslEngineSetfailed,
        c.CURLE_SEND_ERROR => error.SendError,
        c.CURLE_RECV_ERROR => error.RecvError,
        c.CURLE_OBSOLETE57 => error.Obsolete57,
        c.CURLE_SSL_CERTPROBLEM => error.SslCertproblem,
        c.CURLE_SSL_CIPHER => error.SslCipher,
        c.CURLE_PEER_FAILED_VERIFICATION => error.PeerFailedVerification,
        c.CURLE_BAD_CONTENT_ENCODING => error.BadContentEncoding,
        c.CURLE_LDAP_INVALID_URL => error.LdapInvalidUrl,
        c.CURLE_FILESIZE_EXCEEDED => error.FilesizeExceeded,
        c.CURLE_USE_SSL_FAILED => error.UseSslFailed,
        c.CURLE_SEND_FAIL_REWIND => error.SendFailRewind,
        c.CURLE_SSL_ENGINE_INITFAILED => error.SslEngineInitfailed,
        c.CURLE_LOGIN_DENIED => error.LoginDenied,
        c.CURLE_TFTP_NOTFOUND => error.TftpNotfound,
        c.CURLE_TFTP_PERM => error.TftpPerm,
        c.CURLE_REMOTE_DISK_FULL => error.RemoteDiskFull,
        c.CURLE_TFTP_ILLEGAL => error.TftpIllegal,
        c.CURLE_TFTP_UNKNOWNID => error.Tftp_Unknownid,
        c.CURLE_REMOTE_FILE_EXISTS => error.RemoteFileExists,
        c.CURLE_TFTP_NOSUCHUSER => error.TftpNosuchuser,
        c.CURLE_CONV_FAILED => error.ConvFailed,
        c.CURLE_CONV_REQD => error.ConvReqd,
        c.CURLE_SSL_CACERT_BADFILE => error.SslCacertBadfile,
        c.CURLE_REMOTE_FILE_NOT_FOUND => error.RemoteFileNotFound,
        c.CURLE_SSH => error.Ssh,
        c.CURLE_SSL_SHUTDOWN_FAILED => error.SslShutdownFailed,
        c.CURLE_AGAIN => error.Again,
        c.CURLE_SSL_CRL_BADFILE => error.SslCrlBadfile,
        c.CURLE_SSL_ISSUER_ERROR => error.SslIssuerError,
        c.CURLE_FTP_PRET_FAILED => error.FtpPretFailed,
        c.CURLE_RTSP_CSEQ_ERROR => error.RtspCseqError,
        c.CURLE_RTSP_SESSION_ERROR => error.RtspSessionError,
        c.CURLE_FTP_BAD_FILE_LIST => error.FtpBadFileList,
        c.CURLE_CHUNK_FAILED => error.ChunkFailed,
        c.CURLE_NO_CONNECTION_AVAILABLE => error.NoConnectionAvailable,
        c.CURLE_SSL_PINNEDPUBKEYNOTMATCH => error.SslPinnedpubkeynotmatch,
        c.CURLE_SSL_INVALIDCERTSTATUS => error.SslInvalidcertstatus,
        c.CURLE_HTTP2_STREAM => error.Http2Stream,
        c.CURLE_RECURSIVE_API_CALL => error.RecursiveApiCall,
        c.CURLE_AUTH_ERROR => error.AuthError,
        c.CURLE_HTTP3 => error.Http3,
        c.CURLE_QUIC_CONNECT_ERROR => error.QuicConnectError,
        c.CURLE_PROXY => error.Proxy,
        c.CURLE_SSL_CLIENTCERT => error.SslClientCert,

        else => blk: {
            std.debug.assert(false);
            break :blk error.UnknownErrorCode;
        },
    };
}

fn bgFetchFeed(arena: std.mem.Allocator, rowid: u32, url: []const u8) !void {
    var contents: [:0]const u8 = undefined;

    var h = std.hash.Fnv1a_32.init();
    h.update(url);
    const url_hash = h.final();
    const filename = try std.fmt.allocPrint(arena, "url-{d}.xml", .{url_hash});

    if (DEBUG) {
        std.debug.print("  bgFetchFeed fetching {s}\n", .{filename});

        const file = std.fs.cwd().openFile(filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer file.close();

        contents = try file.readToEndAllocOptions(arena, 1024 * 1024 * 20, null, @alignOf(u8), 0);
    } else {
        std.debug.print("  bgFetchFeed fetching {s}\n", .{url});

        const easy = c.curl_easy_init() orelse return error.FailedInit;
        defer c.curl_easy_cleanup(easy);

        const urlZ = try std.fmt.allocPrintSentinel(arena, "{s}", .{url}, 0);
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_URL, urlZ.ptr));
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_ulong, 0)));
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_ACCEPT_ENCODING, "gzip"));
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_FOLLOWLOCATION, @as(c_ulong, 1)));
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_VERBOSE, @as(c_ulong, 1)));

        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_WRITEFUNCTION, struct {
            fn writeFn(ptr: ?[*]u8, size: usize, nmemb: usize, data: ?*anyopaque) callconv(.c) usize {
                _ = size;
                const slice = (ptr orelse return 0)[0..nmemb];
                const fifo: *std.io.Writer.Allocating = @ptrCast(@alignCast(data orelse return 0));

                fifo.writer.writeAll(slice) catch return 0;
                return nmemb;
            }
        }.writeFn));

        // don't deinit the fifo, it's using arena anyway and we need the contents later
        var fifo = std.io.Writer.Allocating.init(arena);
        try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_WRITEDATA, &fifo));
        tryCurl(c.curl_easy_perform(easy)) catch |err| {
            dvui.dialog(@src(), .{}, .{ .window = g_win, .title = "Network Error", .message = try std.fmt.allocPrint(arena, "curl error {any}\ntrying to fetch url:\n{s}", .{ err, url }) });
        };
        var code: isize = 0;
        try tryCurl(c.curl_easy_getinfo(easy, c.CURLINFO_RESPONSE_CODE, &code));
        std.debug.print("  bgFetchFeed curl code {d}\n", .{code});

        // add null byte
        try fifo.writer.writeByte(0);

        const tempslice = fifo.writer.buffered();
        contents = tempslice[0 .. tempslice.len - 1 :0];

        std.debug.print("  bgFetchFeed writing \"{s}\"\n", .{filename});
        const file = std.fs.cwd().createFile(filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer file.close();

        try file.writeAll(contents);
    }

    const doc = c.xmlReadDoc(contents.ptr, null, null, 0);
    defer c.xmlFreeDoc(doc);

    const xpathCtx = c.xmlXPathNewContext(doc);
    defer c.xmlXPathFreeContext(xpathCtx);
    _ = c.xmlXPathRegisterNs(xpathCtx, "itunes", "http://www.itunes.com/dtds/podcast-1.0.dtd");

    {
        const xpathObj = c.xmlXPathEval("/rss/channel", xpathCtx);
        defer c.xmlXPathFreeObject(xpathObj);

        if (xpathObj.*.nodesetval.*.nodeNr > 0) {
            const node = xpathObj.*.nodesetval.*.nodeTab[0];
            _ = c.xmlXPathSetContextNode(node, xpathCtx);

            if (getContent(xpathCtx, "title", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET title=? WHERE rowid=?", i32, .{ str, rowid });
            }

            if (getContent(xpathCtx, "description", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET description=? WHERE rowid=?", i32, .{ str, rowid });
            }

            if (getContent(xpathCtx, "copyright", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET copyright=? WHERE rowid=?", i32, .{ str, rowid });
            }

            if (getContent(xpathCtx, "pubDate", null)) |str| {
                _ = c.setlocale(c.LC_ALL, "C");
                var tm: c.struct_tm = undefined;
                _ = c.strptime(str.ptr, "%a, %e %h %Y %H:%M:%S %z", &tm);
                var buf: [256]u8 = undefined;
                _ = c.strftime(&buf, buf.len, "%s", &tm);
                _ = c.setlocale(c.LC_ALL, "");

                _ = try dbRow(arena, "UPDATE podcast SET pubDate=? WHERE rowid=?", i32, .{ std.mem.sliceTo(&buf, 0), rowid });
            }

            if (getContent(xpathCtx, "lastBuildDate", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET lastBuildDate=? WHERE rowid=?", i32, .{ str, rowid });
            }

            if (getContent(xpathCtx, "link", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET link=? WHERE rowid=?", i32, .{ str, rowid });
            }

            if (getContent(xpathCtx, "image/url", null)) |str| {
                _ = try dbRow(arena, "UPDATE podcast SET image_url=? WHERE rowid=?", i32, .{ str, rowid });
            }
        }
    }

    {
        const xpathObj = c.xmlXPathEval("//item", xpathCtx);
        defer c.xmlXPathFreeObject(xpathObj);

        var i: usize = 0;
        while (i < xpathObj.*.nodesetval.*.nodeNr) : (i += 1) {
            std.debug.print("node {d}\n", .{i});

            const node = xpathObj.*.nodesetval.*.nodeTab[i];
            _ = c.xmlXPathSetContextNode(node, xpathCtx);

            var episodeRow: ?i64 = null;
            if (getContent(xpathCtx, "guid", null)) |str| {
                if (try dbRow(arena, "SELECT rowid FROM episode WHERE podcast_id=? AND guid=?", i64, .{ rowid, str })) |erow| {
                    std.debug.print("podcast {d} existing episode {d} guid {s}\n", .{ rowid, erow, str });
                    episodeRow = erow;
                } else {
                    std.debug.print("podcast {d} new episode guid {s}\n", .{ rowid, str });
                    _ = try dbRow(arena, "INSERT INTO episode (podcast_id, guid) VALUES (?, ?)", i64, .{ rowid, str });
                    if (g_db) |*db| {
                        episodeRow = db.getLastInsertRowID();
                    }
                }
            } else if (getContent(xpathCtx, "title", null)) |str| {
                if (try dbRow(arena, "SELECT rowid FROM episode WHERE podcast_id=? AND title=?", i64, .{ rowid, str })) |erow| {
                    std.debug.print("podcast {d} existing episode {d} title {s}\n", .{ rowid, erow, str });
                    episodeRow = erow;
                } else {
                    std.debug.print("podcast {d} new episode title {s}\n", .{ rowid, str });
                    _ = try dbRow(arena, "INSERT INTO episode (podcast_id, title) VALUES (?, ?)", i64, .{ rowid, str });
                    if (g_db) |*db| {
                        episodeRow = db.getLastInsertRowID();
                    }
                }
            } else if (getContent(xpathCtx, "description", null)) |str| {
                if (try dbRow(arena, "SELECT rowid FROM episode WHERE podcast_id=? AND description=?", i64, .{ rowid, str })) |erow| {
                    std.debug.print("podcast {d} existing episode {d} description {s}\n", .{ rowid, erow, str });
                    episodeRow = erow;
                } else {
                    std.debug.print("podcast {d} new episode description {s}\n", .{ rowid, str });
                    _ = try dbRow(arena, "INSERT INTO episode (podcast_id, description) VALUES (?, ?)", i64, .{ rowid, str });
                    if (g_db) |*db| {
                        episodeRow = db.getLastInsertRowID();
                    }
                }
            }

            if (episodeRow) |erow| {
                if (getContent(xpathCtx, "guid", null)) |str| {
                    _ = try dbRow(arena, "UPDATE episode SET guid=? WHERE rowid=?", i32, .{ str, erow });
                }

                if (getContent(xpathCtx, "title", null)) |str| {
                    _ = try dbRow(arena, "UPDATE episode SET title=? WHERE rowid=?", i32, .{ str, erow });
                }

                if (getContent(xpathCtx, "description", null)) |str| {
                    _ = try dbRow(arena, "UPDATE episode SET description=? WHERE rowid=?", i32, .{ str, erow });
                }

                if (getContent(xpathCtx, "pubDate", null)) |str| {
                    _ = c.setlocale(c.LC_ALL, "C");
                    var tm: c.struct_tm = undefined;
                    _ = c.strptime(str.ptr, "%a, %e %h %Y %H:%M:%S %z", &tm);
                    var buf: [256]u8 = undefined;
                    _ = c.strftime(&buf, buf.len, "%s", &tm);
                    _ = c.setlocale(c.LC_ALL, "");

                    _ = try dbRow(arena, "UPDATE episode SET pubDate=? WHERE rowid=?", i32, .{ std.mem.sliceTo(&buf, 0), erow });
                }

                if (getContent(xpathCtx, "enclosure", "url")) |str| {
                    _ = try dbRow(arena, "UPDATE episode SET enclosure_url=? WHERE rowid=?", i32, .{ str, erow });
                    //std.debug.print("enclosure_url: {s}\n", .{str});
                }

                if (getContent(xpathCtx, "itunes:duration", null)) |str| {
                    std.debug.print("duration: {s}\n", .{str});
                    var it = std.mem.splitBackwardsScalar(u8, str, ':');
                    const secs = std.fmt.parseInt(u32, it.first(), 10) catch 0;
                    const mins = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
                    const hrs = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;

                    const dur = @as(f64, @floatFromInt(secs)) + 60.0 * @as(f64, @floatFromInt(mins)) + 60.0 * 60.0 * @as(f64, @floatFromInt(hrs));

                    _ = try dbRow(arena, "UPDATE episode SET duration=? WHERE rowid=?", i32, .{ dur, erow });
                }
            }
        }
    }
}

fn bgUpdateFeed(arena: std.mem.Allocator, rowid: u32) !void {
    std.debug.print("bgUpdateFeed {d} TODO\n", .{rowid});
    _ = arena;
    // FIXME
    //if (try dbRow(arena, "SELECT url FROM podcast WHERE rowid = ?", []const u8, .{rowid})) |url| {
    //    std.debug.print("  updating url {s}\n", .{url});
    //    var timer = try std.time.Timer.start();
    //    try bgFetchFeed(arena, rowid, url);
    //    const timens = timer.read();
    //    std.debug.print("  fetch took {d}ms\n", .{timens / 1000000});
    //}
}

fn mainGui() !void {
    var window_box = dvui.box(@src(), .{}, .{ .expand = .both, .style = .window, .background = true });
    defer window_box.deinit();

    if (g_db) |db| {
        _ = db;
        var paned = dvui.paned(@src(), .{ .direction = .horizontal, .collapsed_size = 600 }, .{ .expand = .both, .background = false });
        const collapsed = paned.collapsed();

        if (paned.showFirst()) try podcastSide(paned);
        if (paned.showSecond()) try episodeSide(paned);

        paned.deinit();

        if (collapsed) {
            try player();
        }
    }
}

var channel_str: []const u8 = "stereo";
var spec_str: []const u8 = "s16";

fn deleteDialogDisplay(id: dvui.Id) !void {
    _ = dvui.dataGet(null, id, "podcast_id", u32);
    try dvui.dialogDisplay(id);
}

fn deleteDialogCallafter(id: dvui.Id, response: dvui.enums.DialogResponse) !void {
    const podcast_id = dvui.dataGet(null, id, "podcast_id", u32) orelse {
        dvui.log.err("deleteDialogDisplay lost data for dialog {x}\n", .{id});
        dvui.dialogRemove(id);
        return;
    };
    if (response == .ok) {
        _ = try dbRow(dvui.currentWindow().arena(), "DELETE FROM podcast WHERE rowid = ?", u8, .{@as(u32, podcast_id)});
        _ = try dbRow(dvui.currentWindow().arena(), "DELETE FROM episode WHERE podcast_id = ?", u8, .{@as(u32, podcast_id)});
        var buf: [100]u8 = undefined;
        dvui.toast(@src(), .{ .message = std.fmt.bufPrint(&buf, "deleted podcast {d}", .{podcast_id}) catch unreachable });
    }
}

var add_rss_dialog: bool = false;
var delete_mode: bool = false;

const top_bar_height = 40;

fn podcastSide(paned: *dvui.PanedWidget) !void {
    var b = dvui.box(@src(), .{}, .{ .expand = .both });
    defer b.deinit();

    {
        var hb = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = top_bar_height } });
        defer hb.deinit();

        if (dvui.buttonIcon(@src(), "delete_podcast", dvui.entypo.trash, .{}, .{}, .{
            .style = if (delete_mode) .err else .content,
            .expand = .ratio,
            .margin = .{},
        })) {
            delete_mode = !delete_mode;
        }

        const label_width = dvui.themeGet().font_body.textSize("fps 12").w;
        dvui.label(@src(), "fps {d}", .{@round(dvui.FPS())}, .{ .gravity_y = 0.5, .min_size_content = .{ .w = label_width } });

        {
            var menu = dvui.menu(@src(), .horizontal, .{ .gravity_x = 1.0, .expand = .vertical });
            defer menu.deinit();

            if (dvui.menuItemIcon(@src(), "menu", dvui.entypo.menu, .{ .submenu = true }, .{ .expand = .ratio })) |r| {
                var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
                defer fw.deinit();
                if (dvui.menuItemLabel(@src(), "Add RSS", .{}, .{ .expand = .horizontal })) |_| {
                    menu.close();
                    add_rss_dialog = true;
                }

                if (dvui.menuItemLabel(@src(), "Update All", .{}, .{ .expand = .horizontal })) |_| {
                    menu.close();
                    if (g_db) |*db| {
                        const query = "SELECT rowid FROM podcast";
                        var stmt = db.prepare(query) catch {
                            try dbError("{any}\n\npreparing statement:\n\n{s}", .{ db.getDetailedError(), query });
                            return error.DB_ERROR;
                        };
                        defer stmt.deinit();

                        var iter = try stmt.iterator(u32, .{});
                        while (try iter.nextAlloc(dvui.currentWindow().arena(), .{})) |rowid| {
                            bgtask_mutex.lockUncancelable(dvui.io);
                            try bgtasks.append(.{ .kind = .update_feed, .rowid = @as(u32, @intCast(rowid)) });
                            bgtask_mutex.unlock(dvui.io);
                            bgtask_condition.signal(dvui.io);
                        }
                    }
                }
                if (dvui.button(@src(), "DVUI Debug", .{}, .{})) {
                    dvui.toggleDebugWindow();
                }
            }
        }
    }

    if (add_rss_dialog) {
        var dialog = dvui.floatingWindow(@src(), .{ .modal = true, .open_flag = &add_rss_dialog }, .{});
        defer dialog.deinit();

        dialog.dragAreaSet(dvui.windowHeader(.{ .title = "Add RSS Feed", .open_flag = &add_rss_dialog }));

        //dvui.labelNoFmt(@src(), "Add RSS Feed", .{}, .{ .gravity_x = 0.5, .gravity_y = 0.5 });

        const msize = dvui.TextEntryWidget.defaults.fontGet().textSize("M");
        var te = dvui.textEntry(@src(), .{}, .{ .min_size_content = .{ .w = msize.w * 26.0, .h = msize.h } });
        const text = te.textGet();
        if (dvui.firstFrame(te.data().id)) {
            dvui.focusWidget(te.wd.id, null, null);
        }
        te.deinit();

        var box2 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 1.0 });
        defer box2.deinit();
        if (dvui.button(@src(), "Ok", .{}, .{})) {
            dialog.close();
            const url = std.mem.trim(u8, text, " \x00");
            const row = try dbRow(dvui.currentWindow().arena(), "SELECT rowid FROM podcast WHERE url = ?", i32, .{url});
            if (row) |_| {
                dvui.dialog(@src(), .{}, .{ .title = "Note", .message = try std.fmt.allocPrint(dvui.currentWindow().arena(), "url already in db:\n\n{s}", .{url}) });
            } else {
                _ = try dbRow(dvui.currentWindow().arena(), "INSERT INTO podcast (url, speed) VALUES (?, 1.0)", i32, .{url});
                if (g_db) |*db| {
                    const rowid = db.getLastInsertRowID();
                    bgtask_mutex.lockUncancelable(dvui.io);
                    try bgtasks.append(.{ .kind = .update_feed, .rowid = @as(u32, @intCast(rowid)) });
                    bgtask_mutex.unlock(dvui.io);
                    bgtask_condition.signal(dvui.io);
                }
            }
        }
        if (dvui.button(@src(), "Cancel", .{}, .{})) {
            dialog.close();
        }
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });

    if (g_db) |*db| {
        const num_podcasts = try dbRow(dvui.currentWindow().arena(), "SELECT count(*) FROM podcast", usize, .{});

        const query = "SELECT rowid FROM podcast";
        var stmt = db.prepare(query) catch {
            try dbError("{any}\n\npreparing statement:\n\n{s}", .{ db.getDetailedError(), query });
            return error.DB_ERROR;
        };
        defer stmt.deinit();

        var iter = try stmt.iterator(u32, .{});
        var i: usize = 1;
        while (try iter.nextAlloc(dvui.currentWindow().arena(), .{})) |rowid| {
            defer i += 1;

            const title = try dbRow(dvui.currentWindow().arena(), "SELECT title FROM podcast WHERE rowid=?", []const u8, .{rowid}) orelse "Error: No Title";
            var margin: dvui.Rect = .{ .x = 8, .y = 0, .w = 8, .h = 0 };
            var border: dvui.Rect = .{ .x = 1, .y = 0, .w = 1, .h = 0 };
            // FIXME
            //var corner = dvui.Rect.all(0);

            if (i != 1) {
                border.y = 1;
            }

            if (i == 1) {
                margin.y = 8;
                border.y = 1;
                //corner.x = 9;
                //corner.y = 9;
            }

            if (i == num_podcasts) {
                margin.h = 8;
                border.h = 1;
                //corner.w = 9;
                //corner.h = 9;
            }

            var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = i,
                .expand = .horizontal,
                .margin = margin,
                .border = border,
                .background = true,
                //.corner_radius = corner,
                .min_size_content = .{ .h = 40 },
            });
            defer box.deinit();

            if (delete_mode) {
                if (dvui.buttonIcon(@src(), "delete_podcast", dvui.entypo.trash, .{}, .{}, .{
                    .expand = .ratio,
                    .gravity_y = 0.5,
                })) {
                    const num_episodes = (try dbRow(dvui.currentWindow().arena(), "SELECT count(*) FROM episode WHERE podcast_id = ?", u32, .{rowid})).?;

                    const id_mutex = dvui.dialogAdd(null, @src(), 0, deleteDialogDisplay);
                    const id = id_mutex.id;
                    dvui.dataSet(null, id, "_modal", true);
                    dvui.dataSetSlice(null, id, "_title", @as([]const u8, "Delete Podcast?"));
                    dvui.dataSetSlice(null, id, "_message", try std.fmt.allocPrint(dvui.currentWindow().arena(), "Delete podcast \"{s}\" and all {d} episodes?", .{ title, num_episodes }));
                    dvui.dataSetSlice(null, id, "_ok_label", @as([]const u8, "Delete"));
                    dvui.dataSetSlice(null, id, "_cancel_label", @as([]const u8, "Cancel"));
                    dvui.dataSet(null, id, "_callafter", @as(dvui.DialogCallAfterFn, deleteDialogCallafter));
                    dvui.dataSet(null, id, "podcast_id", rowid);
                    id_mutex.mutex.unlock(dvui.io);
                }
            }

            bgtask_mutex.lockUncancelable(dvui.io);
            defer bgtask_mutex.unlock(dvui.io);
            for (bgtasks.items) |*t| {
                if (t.rowid == rowid) {
                    var m = margin;
                    m.w = 0;
                    margin.x = 0;
                    if (dvui.buttonIcon(@src(), "cancel_refresh", dvui.entypo.circle_with_cross, .{}, .{}, .{
                        .expand = .ratio,
                        .rotation = std.math.pi * @as(f32, @floatFromInt(@mod(@divFloor(dvui.frameTimeNS(), 1_000_000), 1000))) / 1000,
                        .gravity_y = 0.5,
                    })) {
                        // TODO: cancel task
                    }

                    dvui.timer(.zero, 250_000);
                    break;
                }
            }

            if (dvui.button(@src(), title, .{}, .{
                .margin = .{},
                //.corner_radius = corner,
                .expand = .both,
            })) {
                g_podcast_id_on_right = rowid;
                if (paned.collapsed()) {
                    paned.animateSplit(0.0);
                }
            }
        }
    }

    scroll.deinit();

    if (!paned.collapsed()) {
        try player();
    }
}

fn episodeSide(paned: *dvui.PanedWidget) !void {
    var b = dvui.box(@src(), .{}, .{ .expand = .both });
    defer b.deinit();

    if (paned.collapsed()) {
        var menu = dvui.menu(@src(), .horizontal, .{ .expand = .horizontal, .min_size_content = .{ .h = top_bar_height } });
        defer menu.deinit();

        if (dvui.menuItemIcon(@src(), "back", dvui.entypo.chevron_left, .{}, .{ .expand = .ratio })) |rr| {
            _ = rr;
            paned.animateSplit(1.0);
        }
    }

    if (g_db) |*db| {
        const num_episodes = try dbRow(dvui.currentWindow().arena(), "SELECT count(*) FROM episode WHERE podcast_id = ?", usize, .{g_podcast_id_on_right}) orelse 0;
        const height: f32 = 120;

        const tmpId = dvui.parentGet().extendId(@src(), 0);
        var scroll_info: dvui.ScrollInfo = .{ .vertical = .given };
        if (dvui.dataGet(null, tmpId, "scroll_info", dvui.ScrollInfo)) |si| {
            scroll_info = si;
            scroll_info.virtual_size.h = height * @as(f32, @floatFromInt(num_episodes));
        }
        defer dvui.dataSet(null, tmpId, "scroll_info", scroll_info);

        var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &scroll_info }, .{ .expand = .both, .background = false });
        defer scroll.deinit();

        var stmt = db.prepare(Episode.query_all) catch {
            try dbError("{any}\n\npreparing statement:\n\n{s}", .{ db.getDetailedError(), Episode.query_all });
            return error.DB_ERROR;
        };
        defer stmt.deinit();

        const visibleRect = scroll_info.viewport;
        var cursor: f32 = 0;

        var iter = try stmt.iterator(Episode, .{g_podcast_id_on_right});
        while (try iter.nextAlloc(dvui.currentWindow().arena(), .{})) |episode| {
            defer cursor += height;
            const r = dvui.Rect{ .x = 0, .y = cursor, .w = 0, .h = height };
            if (visibleRect.intersect(r).h > 0) {
                var tl = dvui.textLayout(@src(), .{}, .{ .id_extra = episode.rowid, .expand = .horizontal, .rect = r });
                defer tl.deinit();

                var cbox = dvui.box(@src(), .{}, .{ .gravity_x = 1.0 });

                const filename = try std.fmt.allocPrint(dvui.currentWindow().arena(), "episode_{d}.aud", .{episode.rowid});
                const file = std.Io.Dir.cwd().openFile(dvui.io, filename, .{}) catch null;

                if (dvui.buttonIcon(@src(), "play", dvui.entypo.controller_play, .{}, .{}, .{ .padding = dvui.Rect.all(6), .min_size_content = .{ .h = 18 } })) {
                    if (file == null) {
                        // TODO: make the play button disabled, and if you click it, it puts this out as a toast
                        dvui.dialog(@src(), .{}, .{ .title = "Error", .message = try std.fmt.allocPrint(dvui.currentWindow().arena(), "Must download first", .{}) });
                    } else {
                        _ = try dbRow(dvui.currentWindow().arena(), "UPDATE player SET episode_id=?", u8, .{episode.rowid});
                        audio_mutex.lockUncancelable(dvui.io);
                        stream_new = true;
                        stream_seek_time = episode.position;
                        buffer.discard(buffer.readableLength());
                        buffer_last_time = stream_seek_time.?;
                        current_time = stream_seek_time.?;
                        if (!playing) {
                            play();
                        }
                        audio_mutex.unlock(dvui.io);
                        audio_condition.signal(dvui.io);
                    }
                }

                if (file) |f| {
                    f.close(dvui.io);

                    if (dvui.buttonIcon(@src(), "delete", dvui.entypo.trash, .{}, .{}, .{ .padding = dvui.Rect.all(6), .min_size_content = .{ .h = 18 } })) {
                        std.Io.Dir.cwd().deleteFile(dvui.io, filename) catch |err| {
                            // TODO: make this a toast
                            dvui.dialog(@src(), .{}, .{ .title = "Delete Error", .message = try std.fmt.allocPrint(dvui.currentWindow().arena(), "error {any}\ntrying to delete file:\n{s}", .{ err, filename }) });
                        };
                    }
                } else {
                    bgtask_mutex.lockUncancelable(dvui.io);
                    defer bgtask_mutex.unlock(dvui.io);
                    for (bgtasks.items) |*t| {
                        if (t.rowid == episode.rowid) {
                            // show progress, make download button into cancel button
                            if (dvui.buttonIcon(@src(), "cancel", dvui.entypo.circle_with_cross, .{}, .{}, .{ .padding = dvui.Rect.all(6), .min_size_content = .{ .h = 18 } })) {
                                t.cancel = true;
                            }
                            break;
                        }
                    } else {
                        if (dvui.buttonIcon(@src(), "download", dvui.entypo.download, .{}, .{}, .{ .padding = dvui.Rect.all(6), .min_size_content = .{ .h = 18 } })) {
                            try bgtasks.append(.{ .kind = .download_episode, .rowid = @as(u32, @intCast(episode.rowid)) });
                            bgtask_condition.signal(dvui.io);
                        }
                    }
                }

                cbox.deinit();

                var tbox = dvui.box(@src(), .{}, .{ .gravity_x = 1.0, .gravity_y = 1.0, .margin = .all(2) });

                const epoch_secs = std.time.epoch.EpochSeconds{ .secs = episode.pubDate };
                const epoch_day = epoch_secs.getEpochDay();
                const year_day = epoch_day.calculateYearDay();
                const month_day = year_day.calculateMonthDay();

                dvui.label(@src(), "{d}/{d}/{d}", .{ year_day.year % 1000, month_day.month.numeric(), month_day.day_index }, .{ .font = dvui.Font.theme(.body).larger(-2), .padding = .{} });

                const hrs = @floor(episode.duration / 60.0 / 60.0);
                const mins = @floor((episode.duration - (hrs * 60.0 * 60.0)) / 60.0);
                const secs = @floor(episode.duration - (hrs * 60.0 * 60.0) - (mins * 60.0));
                dvui.label(@src(), "{d:0>2}:{d:0>2}:{d:0>2}", .{ hrs, mins, secs }, .{ .font = dvui.Font.theme(.body).larger(-2), .padding = .{} });

                tbox.deinit();

                tl.processEvents();

                tl.format("{s}", .{episode.title}, .{ .font = dvui.Font.theme(.title) });
                tl.addText("\n\n", .{});

                //const lorem = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum.";
                //try tl.addText(lorem, .{});
                tl.addText(episode.description, .{ .font = dvui.Font.theme(.body) });
            }
        }
    }
}

fn player() !void {
    var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .background = true });
    defer box.deinit();

    var episode = Episode{ .rowid = 0, .podcast_id = 0, .title = "Episode Title", .description = "", .enclosure_url = "", .position = 0, .duration = 1, .pubDate = 0 };

    const episode_id = try dbRow(dvui.currentWindow().arena(), "SELECT episode_id FROM player", i32, .{});
    if (episode_id) |id| {
        episode = try dbRow(dvui.currentWindow().arena(), Episode.query_one, Episode, .{id}) orelse episode;
    }

    dvui.label(@src(), "{s}", .{episode.title}, .{
        .expand = .horizontal,
        .margin = dvui.Rect{ .x = 8, .y = 4, .w = 8, .h = 4 },
        .font = .theme(.heading),
    });

    audio_mutex.lockUncancelable(dvui.io);
    var curtime = current_time;
    const curspeed = current_speed;
    var curplaying = playing;
    audio_mutex.unlock(dvui.io);

    if (curtime > episode.duration) {
        //std.debug.print("updating episode {d} duration to {d}\n", .{ episode.rowid, curtime });
        _ = dbRow(dvui.currentWindow().arena(), "UPDATE episode SET duration=? WHERE rowid=?", i32, .{ curtime, episode.rowid }) catch {};
    }

    var percent: f32 = @floatCast(curtime / episode.duration);
    if (dvui.slider(@src(), .{ .fraction = &percent }, .{ .expand = .horizontal })) {
        audio_mutex.lockUncancelable(dvui.io);
        defer audio_mutex.unlock(dvui.io);

        stream_seek_time = percent * episode.duration;
        buffer.discard(buffer.readableLength());
        buffer_last_time = stream_seek_time.?;
        current_time = stream_seek_time.?;
        curtime = current_time;

        audio_condition.signal(dvui.io);
    }

    {
        var box3 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 4, .y = 4, .w = 4, .h = 4 } });
        defer box3.deinit();

        const time_max_size = dvui.themeGet().font_body.textSize("0:00:00");

        //std.debug.print("curtime {d}\n", .{curtime});
        const hrs = @floor(curtime / 60.0 / 60.0);
        const mins = @floor((curtime - (hrs * 60.0 * 60.0)) / 60.0);
        const secs = @floor(curtime - (hrs * 60.0 * 60.0) - (mins * 60.0));
        if (hrs > 0) {
            dvui.label(@src(), "{d}:{d:0>2}:{d:0>2}", .{ hrs, mins, secs }, .{ .min_size_content = time_max_size });
        } else {
            dvui.label(@src(), "{d:0>2}:{d:0>2}", .{ mins, secs }, .{ .min_size_content = time_max_size });
        }

        {
            var box4 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer box4.deinit();

            _ = dvui.spacer(@src(), .{ .expand = .horizontal });

            var speed: f32 = 1.0;
            if (episode_id) |_| {
                speed = try dbRow(dvui.currentWindow().arena(), "SELECT speed FROM podcast WHERE rowid = ?", f32, .{episode.podcast_id}) orelse 1.0;
                if (speed == 0) speed = 1.0;
                speed = @min(2.0, @max(0.8, speed));
            }

            //try dvui.label(@src(), "{d:.2}", .{speed}, .{});

            if (dvui.buttonIcon(@src(), "speed down", dvui.entypo.minus, .{}, .{}, .{ .min_size_content = .{ .h = 18 } })) {
                speed -= 0.1;
                speed = @max(0.8, speed);
                _ = dbRow(dvui.currentWindow().arena(), "UPDATE podcast SET speed=? WHERE rowid=?", i32, .{ speed, episode.podcast_id }) catch {};
            }

            const entries = [_][]const u8{
                "0.8x",
                "0.9x",
                "1.0x",
                "1.1x",
                "1.2x",
                "1.3x",
                "1.4x",
                "1.5x",
                "1.6x",
                "1.7x",
                "1.8x",
                "1.9x",
                "2.0x",
            };
            var choice: usize = @intFromFloat(@round((speed - 0.8) / 0.1));

            if (dvui.dropdown(@src(), &entries, .{ .choice = &choice }, .{}, .{ .expand = .vertical, .min_size_content = .{ .w = 50 } })) {
                speed = 0.8 + 0.1 * @as(f32, @floatFromInt(choice));
                _ = dbRow(dvui.currentWindow().arena(), "UPDATE podcast SET speed=? WHERE rowid=?", i32, .{ speed, episode.podcast_id }) catch {};
            }

            if (dvui.buttonIcon(@src(), "speed up", dvui.entypo.plus, .{}, .{}, .{ .min_size_content = .{ .h = 18 } })) {
                speed += 0.1;
                speed = @min(2.0, speed);
                _ = dbRow(dvui.currentWindow().arena(), "UPDATE podcast SET speed=? WHERE rowid=?", i32, .{ speed, episode.podcast_id }) catch {};
            }

            _ = dvui.spacer(@src(), .{ .expand = .horizontal });

            if (curspeed != speed) {
                audio_mutex.lockUncancelable(dvui.io);
                defer audio_mutex.unlock(dvui.io);

                current_speed = speed;
                //std.debug.print("setting speed {d}\n", .{current_speed});
                stream_seek_time = @max(0.0, current_time - 1.0);
                buffer.discard(buffer.readableLength());
                buffer_last_time = stream_seek_time.?;
                current_time = stream_seek_time.?;
                curtime = current_time;

                audio_condition.signal(dvui.io);
            }
        }

        const time_left = @max(0, episode.duration - curtime);
        const hrs_left = @floor(time_left / 60.0 / 60.0);
        const mins_left = @floor((time_left - (hrs_left * 60.0 * 60.0)) / 60.0);
        const secs_left = @floor(time_left - (hrs_left * 60.0 * 60.0) - (mins_left * 60.0));
        if (hrs_left > 0) {
            dvui.label(@src(), "{d}:{d:0>2}:{d:0>2}", .{ hrs_left, mins_left, secs_left }, .{ .min_size_content = time_max_size, .gravity_x = 1.0, .gravity_y = 0.5 });
        } else {
            dvui.label(@src(), "{d:0>2}:{d:0>2}", .{ mins_left, secs_left }, .{ .min_size_content = time_max_size, .gravity_x = 1.0, .gravity_y = 0.5 });
        }
    }

    var button_box = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 4, .y = 0, .w = 4, .h = 4 } });
    defer button_box.deinit();

    const oo2 = dvui.Options{ .expand = .both, .gravity_y = 0.5, .min_size_content = .{ .h = 20 } };

    if (dvui.buttonIcon(@src(), "back", dvui.entypo.controller_fast_backward, .{}, .{}, oo2)) {
        audio_mutex.lockUncancelable(dvui.io);
        defer audio_mutex.unlock(dvui.io);

        stream_seek_time = @max(0.0, current_time - 5.0);
        buffer.discard(buffer.readableLength());
        buffer_last_time = stream_seek_time.?;
        current_time = stream_seek_time.?;
        curtime = current_time;

        audio_condition.signal(dvui.io);
    }

    if (dvui.buttonIcon(@src(), if (curplaying) "pause" else "play", if (curplaying) dvui.entypo.controller_pause else dvui.entypo.controller_play, .{}, .{}, oo2)) {
        audio_mutex.lockUncancelable(dvui.io);
        defer audio_mutex.unlock(dvui.io);

        if (playing) {
            pause();
        } else {
            play();
        }

        curplaying = playing;
    }

    if (dvui.buttonIcon(@src(), "forward", dvui.entypo.controller_fast_forward, .{}, .{}, oo2)) {
        audio_mutex.lockUncancelable(dvui.io);
        defer audio_mutex.unlock(dvui.io);

        stream_seek_time = current_time + 5.0;
        if (!playing) {
            stream_seek_time = @min(stream_seek_time.?, episode.duration);
        }
        buffer.discard(buffer.readableLength());
        buffer_last_time = stream_seek_time.?;
        current_time = stream_seek_time.?;
        curtime = current_time;

        audio_condition.signal(dvui.io);
    }

    if (episode.position != curtime) {
        //std.debug.print("updating episode {d} position to {d}\n", .{ episode.rowid, curtime });
        _ = dbRow(dvui.currentWindow().arena(), "UPDATE episode SET position=? WHERE rowid=?", i32, .{ curtime, episode.rowid }) catch {};
    }

    if (curplaying) {
        const timerId = dvui.parentGet().extendId(@src(), 0);
        const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
        const left: i32 = @intCast(@rem(millis, 1000));

        if (dvui.timerDoneOrNone(timerId)) {
            const wait = 1000 * (1000 - left);
            dvui.timer(timerId, wait);
        }
    }
}

// all of these variables are protected by audio_mutex
var audio_mutex: std.Io.Mutex = .init;
var audio_condition: std.Io.Condition = .init;
var audio_device: *Backend.c.SDL_AudioStream = undefined;
var audio_spec: Backend.c.SDL_AudioSpec = undefined;
var playing = false;
var stream_new = true;
var stream_seek_time: ?f64 = null;
var buffer_data: [std.math.pow(usize, 2, 19)]u8 = undefined;
var buffer: RingBuffer = .{ .data = &buffer_data };
var buffer_eof = false;
var stream_timebase: f64 = 1.0;
var buffer_last_time: f64 = 0;
var current_time: f64 = 0;
var current_speed: f32 = 1.0;

// must hold audio_mutex when calling this
fn play() void {
    std.debug.print("play\n", .{});
    if (playing) {
        std.debug.print("already playing\n", .{});
        return;
    }

    playing = true;
    audio_condition.signal(dvui.io);

    // see comment above audio_callback
    audio_mutex.unlock(dvui.io);
    _ = Backend.c.SDL_ResumeAudioStreamDevice(audio_device);
    audio_mutex.lockUncancelable(dvui.io);
}

// must hold audio_mutex when calling this
fn pause() void {
    std.debug.print("pause\n", .{});
    if (!playing) {
        std.debug.print("already paused\n", .{});
        return;
    }
    playing = false;

    // see comment above audio_callback
    audio_mutex.unlock(dvui.io);
    _ = Backend.c.SDL_PauseAudioStreamDevice(audio_device);
    audio_mutex.lockUncancelable(dvui.io);
}

//var sine_phase: usize = 0;

// Locking: SDL locks the stream during audio_callback, and also locks it
// inside SDL_PauseAudioStreamDevice/SDL_ResumeAudioStreamDevice.  So we'll
// deadlock if play/pause is run (on a separate thread) while audio_callback is
// waiting to lock audio_mutex.  Calling pause inside audio_callback is okay
// because SDL's locks can nest (but only on a single thread).
export fn audio_callback(user_data: ?*anyopaque, stream: ?*Backend.c.SDL_AudioStream, additional: c_int, _: c_int) void {
    _ = user_data;
    const len: usize = @intCast(additional);
    var i: usize = 0;

    audio_mutex.lockUncancelable(dvui.io);
    defer audio_mutex.unlock(dvui.io);

    //{
    //    const size = @min(len, buffer.readableSlice().len);
    //    std.debug.print("callback {d} {d}\n", .{ len, buffer.readableSlice().len });
    //    const endian = @import("builtin").cpu.arch.endian();

    //    var buf = g_win.gpa.alloc(u8, size) catch unreachable;
    //    defer g_win.gpa.free(buf);

    //    for (0..size / 4) |ii| {
    //        const fval: f32 = 10000.0 * @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(sine_phase + ii)) * 440 / @as(f32, @floatFromInt(audio_spec.freq)));
    //        //std.debug.print("{d} ", .{fval});
    //        const val: i16 = @intFromFloat(fval);
    //        std.mem.writeInt(i16, buf[ii * 4 ..][0..2], val, endian);
    //        std.mem.writeInt(i16, buf[ii * 4 + 2 ..][0..2], val, endian);
    //    }
    //    _ = Backend.c.SDL_PutAudioStreamData(stream.?, buf.ptr, @intCast(size));
    //    sine_phase += size / 4;
    //}

    while (i < len and buffer.readableLength() > 0) {
        const size = @min(len - i, buffer.readableSlice().len);

        _ = Backend.c.SDL_PutAudioStreamData(stream.?, buffer.readableSlice().ptr, @intCast(size));
        i += size;
        buffer.discard(size);
        current_time = buffer_last_time - (@as(f64, @floatFromInt(buffer.readableLength())) / @as(f64, @floatFromInt(audio_spec.freq * 2 * 2)));

        if (!buffer_eof and buffer.readableLength() < buffer.writableLength()) {
            // buffer is less than half full
            audio_condition.signal(dvui.io);
        }
    }

    if (i < len) {
        //std.debug.print("inserting silence: {d}\n", .{len - i});
        const zeros: [100]u8 = @splat(0);
        while (i < len) {
            const size = @min(len - i, zeros.len);
            _ = Backend.c.SDL_PutAudioStreamData(stream.?, &zeros, @intCast(size));
            i += size;
        }

        if (buffer_eof) {
            // played all the way to the end
            //std.debug.print("ac: eof\n", .{});
            buffer_eof = false;
            stream_new = true;
            pause();

            // refresh dvui
            dvui.refresh(g_win, @src(), null);
        }
    }
}

fn playback_thread() !void {
    var buf: [256]u8 = undefined;

    var arena_allocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    stream: while (true) {
        // wait to play
        audio_mutex.lockUncancelable(dvui.io);
        while (!playing) {
            audio_condition.waitUncancelable(dvui.io, &audio_mutex);
        }
        audio_mutex.unlock(dvui.io);
        stream_new = false;
        //std.debug.print("playback starting\n", .{});

        const rowid = try dbRow(arena, "SELECT episode_id FROM player", i32, .{}) orelse 0;
        if (rowid == 0) {
            audio_mutex.lockUncancelable(dvui.io);
            pause();
            audio_mutex.unlock(dvui.io);
            continue :stream;
        }

        const name = try std.fmt.allocPrintSentinel(arena, "episode_{d}.aud", .{rowid}, 0);
        const filename: [*c]u8 = @ptrCast(name);

        var avfc: ?*c.AVFormatContext = null;
        var err = c.avformat_open_input(&avfc, filename, null, null);
        if (err != 0) {
            _ = c.av_strerror(err, &buf, 256);
            std.debug.print("avformat_open_input err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
            return;
        }

        defer c.avformat_close_input(&avfc);

        // unsure if this is needed
        //c.av_format_inject_global_side_data(avfc);

        err = c.avformat_find_stream_info(avfc, null);
        if (err != 0) {
            _ = c.av_strerror(err, &buf, 256);
            std.debug.print("avformat_find_stream_info err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
            return;
        }

        c.av_dump_format(avfc, 0, filename, 0);

        const audio_stream_idx = c.av_find_best_stream(avfc, c.AVMEDIA_TYPE_AUDIO, -1, -1, null, 0);
        if (audio_stream_idx < 0) {
            _ = c.av_strerror(audio_stream_idx, &buf, 256);
            std.debug.print("av_find_best_stream err {d} : {s}\n", .{ audio_stream_idx, std.mem.sliceTo(&buf, 0) });
            return;
        }

        const avstream = avfc.?.streams[@as(usize, @intCast(audio_stream_idx))];
        var avctx: *c.AVCodecContext = c.avcodec_alloc_context3(null);
        defer c.avcodec_free_context(@ptrCast(&avctx));

        err = c.avcodec_parameters_to_context(avctx, avstream.*.codecpar);
        if (err != 0) {
            _ = c.av_strerror(err, &buf, 256);
            std.debug.print("avcodec_parameters_to_context err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
            return;
        }

        audio_mutex.lockUncancelable(dvui.io);
        stream_timebase = @as(f64, @floatFromInt(avstream.*.time_base.num)) / @as(f64, @floatFromInt(avstream.*.time_base.den));
        //std.debug.print("timebase {d}\n", .{stream_timebase});
        var duration: ?f64 = null;
        if (avstream.*.duration != c.AV_NOPTS_VALUE) {
            duration = @as(f64, @floatFromInt(avstream.*.duration)) * stream_timebase;
        }
        audio_mutex.unlock(dvui.io);

        if (duration) |d| {
            //std.debug.print("av duration: {d}\n", .{d});
            _ = dbRow(arena, "UPDATE episode SET duration=? WHERE rowid=?", i32, .{ d, rowid }) catch {};
        } else {
            //std.debug.print("av duration: N/A\n", .{});
        }

        const codec = c.avcodec_find_decoder(avctx.codec_id);
        if (codec == 0) {
            std.debug.print("no decoder found for codec {s}\n", .{c.avcodec_get_name(avctx.codec_id)});
            return;
        }

        err = c.avcodec_open2(avctx, codec, null);
        if (err != 0) {
            _ = c.av_strerror(err, &buf, 256);
            std.debug.print("avcodec_open2 err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
            return;
        }

        avstream.*.discard = c.AVDISCARD_DEFAULT;
        var target_ch_layout: c.AVChannelLayout = undefined;
        c.av_channel_layout_default(&target_ch_layout, 2);

        var frame: *c.AVFrame = c.av_frame_alloc();
        defer c.av_frame_free(@ptrCast(&frame));
        var outframe: *c.AVFrame = c.av_frame_alloc();
        defer c.av_frame_free(@ptrCast(&outframe));
        const pkt: *c.AVPacket = c.av_packet_alloc();
        var graph: ?*c.AVFilterGraph = null;
        var graph_src: ?*c.AVFilterContext = null;
        var graph_sink: ?*c.AVFilterContext = null;

        seek: while (true) {
            defer {
                c.avcodec_flush_buffers(avctx);

                if (graph != null) {
                    c.avfilter_graph_free(&graph);
                    graph = null;
                }
            }

            audio_mutex.lockUncancelable(dvui.io);
            while (!playing) {
                audio_condition.waitUncancelable(dvui.io, &audio_mutex);
            }
            audio_mutex.unlock(dvui.io);
            //std.debug.print("seek starting\n", .{});

            if (stream_seek_time) |st| {
                stream_seek_time = null;
                std.debug.print("seeking to {d}\n", .{st});
                err = c.avformat_seek_file(avfc, audio_stream_idx, 0, @as(i64, @intFromFloat(st / stream_timebase)), std.math.maxInt(i64), 0);
                if (err != 0) {
                    _ = c.av_strerror(err, &buf, 256);
                    std.debug.print("av_format_seek_file err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                    return;
                }
            }

            var eof_file = false;
            while (true) {
                // checkout av_read_pause and av_read_play if doing a network stream

                if (!eof_file) {
                    err = c.av_read_frame(avfc, pkt);
                    defer c.av_packet_unref(pkt);
                    if (err == c.AVERROR_EOF) {
                        std.debug.print("read_frame eof\n", .{});
                        eof_file = true;
                    } else if (err != 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("read_frame err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    err = c.avcodec_send_packet(avctx, if (eof_file) null else pkt);
                    // could return eagain if codec is full, have to call receive_frame to proceed
                    if (err == c.AVERROR(c.EAGAIN)) {
                        std.debug.print("avcodec_send_packet eagain\n", .{});
                    } else if (err != 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("send_packet err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        // could be a spurious bug like extra invalid data
                        // TODO: count number of sequential errors and bail if too many
                        continue;
                    }
                }

                const ret = c.avcodec_receive_frame(avctx, frame);
                // could return eagain if codec is empty, have to call send_packet to proceed
                if (ret == c.AVERROR_EOF) {
                    std.debug.print("receive_frame eof\n", .{});

                    audio_mutex.lockUncancelable(dvui.io);
                    defer audio_mutex.unlock(dvui.io);
                    // signal audio_callback to pause when it runs out of samples
                    buffer_eof = true;

                    while (true) {
                        audio_condition.waitUncancelable(dvui.io, &audio_mutex);

                        if (stream_new) {
                            continue :stream;
                        }

                        if (stream_seek_time != null) {
                            continue :seek;
                        }
                    }
                } else if (ret == c.AVERROR(c.EAGAIN)) {
                    //std.debug.print("receive_frame eagain\n", .{});
                    continue;
                } else if (ret < 0) {
                    _ = c.av_strerror(ret, &buf, 256);
                    std.debug.print("receive_frame err {d} : {s}\n", .{ ret, std.mem.sliceTo(&buf, 0) });
                    return;
                }

                if (graph == null) {
                    graph = c.avfilter_graph_alloc();

                    var ch_layout: [64]u8 = undefined;
                    _ = c.av_channel_layout_describe(&avctx.ch_layout, &ch_layout, ch_layout.len);
                    const asrc_args = try std.fmt.bufPrintSentinel(&buf, "sample_rate={d}:sample_fmt={s}:time_base=1/{d}:channel_layout={s}", .{ frame.sample_rate, c.av_get_sample_fmt_name(frame.*.format), frame.sample_rate, ch_layout }, 0);

                    err = c.avfilter_graph_create_filter(&graph_src, c.avfilter_get_by_name("abuffer"), "in", asrc_args, null, graph);
                    if (err != 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("graph_src init err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    err = c.avfilter_graph_create_filter(&graph_sink, c.avfilter_get_by_name("abuffersink"), "out", null, null, graph);
                    if (err != 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("graph_sink init err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    var outputs: ?*c.AVFilterInOut = c.avfilter_inout_alloc();
                    outputs.?.name = c.av_strdup("in");
                    outputs.?.filter_ctx = graph_src;
                    outputs.?.pad_idx = 0;
                    outputs.?.next = null;

                    var inputs: ?*c.AVFilterInOut = c.avfilter_inout_alloc();
                    inputs.?.name = c.av_strdup("out");
                    inputs.?.filter_ctx = graph_sink;
                    inputs.?.pad_idx = 0;
                    inputs.?.next = null;

                    audio_mutex.lockUncancelable(dvui.io);
                    const filtergraph = try std.fmt.bufPrintSentinel(&buf, "aresample={d},aformat=sample_fmts={s}:channel_layouts={s},atempo={d}", .{ audio_spec.freq, spec_str, channel_str, current_speed }, 0);
                    audio_mutex.unlock(dvui.io);
                    std.debug.print("filtergraph {s}\n", .{filtergraph});

                    err = c.avfilter_graph_parse_ptr(graph, filtergraph, &inputs, &outputs, null);
                    if (err < 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("Error avfilter_graph_parse_ptr {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    err = c.avfilter_graph_config(graph, null);
                    if (err < 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("Error configuring the filter graph {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    const dump = c.avfilter_graph_dump(graph, null);
                    std.debug.print("graph: \n{s}\n", .{dump});

                    c.avfilter_inout_free(&outputs);
                    c.avfilter_inout_free(&inputs);
                }

                err = c.av_buffersrc_add_frame(graph_src, frame);
                if (err < 0) {
                    _ = c.av_strerror(err, &buf, 256);
                    std.debug.print("Error adding frame to graph_src {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                    return;
                }

                c.av_frame_unref(frame);

                while (true) {
                    err = c.av_buffersink_get_frame(graph_sink, outframe);
                    if (err == c.AVERROR_EOF) {
                        std.debug.print("graph_sink eof\n", .{});
                        break;
                    } else if (err == c.AVERROR(c.EAGAIN)) {
                        //std.debug.print("graph_sink again\n", .{});
                        break;
                    } else if (err < 0) {
                        _ = c.av_strerror(err, &buf, 256);
                        std.debug.print("graph_sink err {d} : {s}\n", .{ err, std.mem.sliceTo(&buf, 0) });
                        return;
                    }

                    defer c.av_frame_unref(outframe);

                    const data_size: usize = @intCast(outframe.nb_samples * 2 * 2); // 2 bytes per sample per channel

                    audio_mutex.lockUncancelable(dvui.io);
                    defer audio_mutex.unlock(dvui.io);

                    while (buffer.writableLength() < data_size) {
                        audio_condition.waitUncancelable(dvui.io, &audio_mutex);
                    }

                    if (stream_new) {
                        continue :stream;
                    }

                    if (stream_seek_time != null) {
                        continue :seek;
                    }

                    var slice = buffer.writableWithSize(data_size);
                    for (0..data_size) |i| {
                        slice[i] = outframe.data[0][i];
                    }
                    const seconds_written = @as(f64, @floatFromInt(outframe.nb_samples)) / @as(f64, @floatFromInt(audio_spec.freq));

                    buffer_last_time = @as(f64, @floatFromInt(outframe.*.best_effort_timestamp)) * stream_timebase + seconds_written;
                }
            }
        }
    }
}

fn bg_thread() !void {
    while (true) {
        var arena_allocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_allocator.deinit();
        const arena = arena_allocator.allocator();

        bgtask_mutex.lockUncancelable(dvui.io);
        while (bgtasks.items.len == 0) {
            bgtask_condition.waitUncancelable(dvui.io, &bgtask_mutex);
        }
        const t = bgtasks.items[0];
        if (t.cancel) {
            std.debug.print("bg cancelled before start {}\n", .{t});
            _ = bgtasks.orderedRemove(0);
            bgtask_mutex.unlock(dvui.io);
            continue;
        }
        bgtask_mutex.unlock(dvui.io);

        std.debug.print("bg starting {}\n", .{t});

        // do task
        switch (t.kind) {
            .update_feed => {
                try bgUpdateFeed(arena, t.rowid);
            },
            .download_episode => {
                const episode = try dbRow(arena, Episode.query_one, Episode, .{t.rowid}) orelse break;

                if (DEBUG) {
                    std.debug.print("DEBUG: would be downloading url {s}\n", .{episode.enclosure_url});
                } else {
                    std.debug.print("downloading url {s}\n", .{episode.enclosure_url});

                    const easy = c.curl_easy_init() orelse return error.FailedInit;
                    defer c.curl_easy_cleanup(easy);

                    const urlZ = try std.fmt.allocPrintSentinel(arena, "{s}", .{episode.enclosure_url}, 0);
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_URL, urlZ.ptr));
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_ulong, 0)));
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_ACCEPT_ENCODING, "gzip"));
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_FOLLOWLOCATION, @as(c_ulong, 1)));
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_VERBOSE, @as(c_ulong, 1)));

                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_WRITEFUNCTION, struct {
                        fn writeFn(ptr: ?[*]u8, size: usize, nmemb: usize, data: ?*anyopaque) callconv(.c) usize {
                            _ = size;
                            const slice = (ptr orelse return 0)[0..nmemb];
                            const fifo: *std.io.Writer.Allocating = @ptrCast(@alignCast(data orelse return 0));

                            fifo.writer.writeAll(slice) catch return 0;
                            return nmemb;
                        }
                    }.writeFn));

                    // don't deinit the fifo, it's using arena anyway and we need the contents later
                    var fifo = std.io.Writer.Allocating.init(arena);
                    try tryCurl(c.curl_easy_setopt(easy, c.CURLOPT_WRITEDATA, &fifo));
                    tryCurl(c.curl_easy_perform(easy)) catch |err| {
                        dvui.dialog(@src(), .{}, .{ .window = g_win, .title = "Network Error", .message = try std.fmt.allocPrint(arena, "curl error {any}\ntrying to fetch url:\n{s}", .{ err, urlZ }) });
                    };
                    var code: isize = 0;
                    try tryCurl(c.curl_easy_getinfo(easy, c.CURLINFO_RESPONSE_CODE, &code));
                    std.debug.print("  download_episode {d} curl code {d}\n", .{ t.rowid, code });

                    // add null byte
                    try fifo.writer.writeByte(0);

                    const tempslice = fifo.writer.buffered();

                    const filename = try std.fmt.allocPrint(arena, "episode_{d}.aud", .{t.rowid});
                    const file = std.fs.cwd().createFile(filename, .{}) catch |err| {
                        dvui.dialog(@src(), .{}, .{ .window = g_win, .title = "File Error", .message = try std.fmt.allocPrint(arena, "error {any}\ntrying to write to file:\n{s}", .{ err, filename }) });
                        break;
                    };

                    try file.writeAll(tempslice[0 .. tempslice.len - 1 :0]);
                    file.close();
                    std.debug.print("  downloaded episode {d} to file {s}\n", .{ t.rowid, try std.fs.cwd().realpathAlloc(arena, filename) });
                }
            },
        }

        bgtask_mutex.lockUncancelable(dvui.io);
        if (t.cancel) {
            std.debug.print("bg cancel {}\n", .{t});
        } else {
            std.debug.print("bg done {}\n", .{t});
        }
        _ = bgtasks.orderedRemove(0);
        bgtask_mutex.unlock(dvui.io);

        // refresh gui
        dvui.refresh(g_win, @src(), null);
    }
}

const RingBuffer = struct {
    data: []u8,
    read: usize = 0,
    write: usize = 0,

    pub fn readableLength(self: *RingBuffer) usize {
        if (self.write >= self.read) {
            return self.write - self.read;
        } else {
            return self.data.len - self.read + self.write;
        }
    }

    pub fn readableSlice(self: *RingBuffer) []u8 {
        if (self.write >= self.read) {
            return self.data[self.read..self.write];
        } else {
            return self.data[self.read..];
        }
    }

    pub fn discard(self: *RingBuffer, num: usize) void {
        //std.debug.print("discard {d}\n", .{num});
        std.debug.assert(num <= self.readableLength());
        self.read = (self.read + num) % self.data.len;
    }

    pub fn writableLength(self: *RingBuffer) usize {
        if (self.write == self.read) {
            return self.data.len - 1;
        } else if (self.write < self.read) {
            return self.read - self.write - 1;
        } else {
            return self.data.len - self.write + self.read - 1;
        }
    }

    pub fn writableWithSize(self: *RingBuffer, size: usize) []u8 {
        //std.debug.print("writableWithSize {d}\n", .{size});
        std.debug.assert(size <= self.writableLength());
        if (self.write < self.read) {
            const ret = self.data[self.write .. self.read - 1][0..size];
            self.write += size;
            return ret;
        } else {
            if (size <= (self.data.len - self.write)) {
                const ret = self.data[self.write..][0..size];
                self.write += size;
                return ret;
            } else {
                const len = self.readableLength();
                @memmove(self.data[0..len], self.data[self.read..self.write]);
                self.read = 0;
                self.write = len;
                return self.writableWithSize(size);
            }
        }
    }
};

// Used by addTranslateC() in build.zig
#define _XOPEN_SOURCE 1
#include "time.h"
#include "locale.h"

#include "libxml/parser.h"

#define LIBXML_XPATH_ENABLED 1
#include "libxml/xpath.h"
#include "libxml/xpathInternals.h"

#include "libavformat/avformat.h"
#include "libavcodec/avcodec.h"
#include "libavfilter/avfilter.h"
#include "libavfilter/buffersink.h"
#include "libavfilter/buffersrc.h"
#include "libavutil/opt.h"


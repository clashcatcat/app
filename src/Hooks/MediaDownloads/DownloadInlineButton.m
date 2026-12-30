//
//  DownloadInlineButton.m
//  NeoFreeBird
//
//  Original author: BandarHelal at 09/04/2022
//  Modified by: actuallyaridan at 27/04/2025
//

#import "DownloadInlineButton.h"
#import <objc/message.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import "Core/BHTBundle.h"
#import "Core/BHTSettings.h"

#pragma mark - Helpers
static UIWindow* KeyWindow(void) {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class])
            continue;
        for (UIWindow* window in ((UIWindowScene*)scene).windows) {
            if (window.isKeyWindow)
                return window;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

static UIViewController* TopMostController(void) {
    UIViewController* top = KeyWindow().rootViewController;
    while (top.presentedViewController)
        top = top.presentedViewController;
    return top;
}

static NSArray<NSString*>* HLSPlaylistResolutions(NSString* playlist) {
    static NSRegularExpression* resolutionAttribute;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        resolutionAttribute = [NSRegularExpression
            regularExpressionWithPattern:@"^#EXT-X-STREAM-INF:(?:[A-Z0-9-]+=(?:\"[^\"]*\"|[^\",]+),)*"
                                         @"RESOLUTION=([1-9][0-9]*x[1-9][0-9]*)(?:,|$)"
                                 options:0
                                   error:NULL];
    });

    NSMutableArray<NSString*>* resolutions = [NSMutableArray new];
    NSArray<NSString*>* lines =
        [playlist componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString* line in lines) {
        if (![line hasPrefix:@"#EXT-X-STREAM-INF:"])
            continue;

        NSTextCheckingResult* match = [resolutionAttribute firstMatchInString:line
                                                                      options:0
                                                                        range:NSMakeRange(0, line.length)];
        if (!match)
            return nil;

        [resolutions addObject:[line substringWithRange:[match rangeAtIndex:1]]];
    }
    return resolutions.count ? resolutions : nil;
}

static void LookupHLSResolutions(NSURL* url, BOOL hasMP4,
                                 void (^completion)(NSArray<NSString*>*, double)) {
    static NSURLSession* session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration* configuration =
            NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.timeoutIntervalForRequest = 5;
        configuration.timeoutIntervalForResource = 5;
        session = [NSURLSession sessionWithConfiguration:configuration];
    });

    void (^didLoadPlaylist)(NSData*, NSURLResponse*, NSError*) = ^(
        NSData* data, NSURLResponse* response, NSError* error) {
        NSString* playlist = nil;
        if (!error && [response isKindOfClass:NSHTTPURLResponse.class] &&
            ((NSHTTPURLResponse*)response).statusCode / 100 == 2 && data.length > 0) {
            playlist = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }

        BOOL receivedPlaylist = [playlist hasPrefix:@"#EXTM3U"];
        NSArray<NSString*>* resolutions =
            receivedPlaylist ? HLSPlaylistResolutions(playlist) : nil;
        if (resolutions || (!receivedPlaylist && hasMP4)) {
            completion(resolutions ?: @[], 0);
            return;
        }

        // Media playlists and masters without RESOLUTION still need a probe.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            MediaInformation* info = [BHTManager getM3U8Information:url];
            NSMutableArray<NSString*>* probedResolutions = [NSMutableArray new];
            for (StreamInformation* stream in [info getStreams]) {
                NSNumber* width = [stream getWidth];
                NSNumber* height = [stream getHeight];
                if (width != nil && height != nil)
                    [probedResolutions addObject:
                                           [NSString stringWithFormat:@"%@x%@", width, height]];
            }
            completion(probedResolutions, [info getDuration].doubleValue * 1000.0);
        });
    };
    [[session dataTaskWithURL:url completionHandler:didLoadPlaylist] resume];
}

// Validate the bytes, not the extension. Never substitute the MP4 source.
static NSUInteger NFBGIFFrames(NSURL *url) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return 0;
    CFStringRef type = CGImageSourceGetType(src);
    NSUInteger count = type && CFEqual(type, CFSTR("com.compuserve.gif")) &&
        CGImageSourceGetStatus(src) == kCGImageStatusComplete ? CGImageSourceGetCount(src) : 0;
    CFRelease(src);
    return count;
}

#pragma mark - DownloadInlineButton
@interface DownloadInlineButton () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) TFNHUD* hud;
@property (nonatomic) BOOL nfb_forceGIF;
@property (nonatomic) NSUInteger nfb_frames;
@property (nonatomic, copy) NSString *nfb_error;
- (void)nfb_downloadNextInQueue;
@property (nonatomic, strong) NSArray<TFSTwitterEntityMedia*>* nfb_queue;
@property (nonatomic, assign) NSUInteger nfb_queueIndex;
@property (nonatomic, assign) NSUInteger nfb_successCount;
@property (nonatomic, assign) NSUInteger nfb_failureCount;
@end

@implementation DownloadInlineButton

#pragma mark - Download handler
- (void)presentDownloadOptionsForMediaEntities:(NSArray*)mediaEntities {
    @try {
        NSString* fallbackTitle = [[BHTBundle sharedBundle]
            localizedStringForKey:@"DOWNLOAD_VIDEOS_TITLE"];
        NSString* stringsPath = [NSBundle.mainBundle pathForResource:@"T1Strings_T1Strings"
                                                              ofType:@"bundle"];
        NSBundle* strings = stringsPath ? [NSBundle bundleWithPath:stringsPath] : nil;
        NSString* downloadTitle = [strings localizedStringForKey:@"DOWNLOAD_ACTIVITY_VIEW_LABEL"
                                                           value:fallbackTitle
                                                           table:nil]
                                      ?: fallbackTitle;

        void (^showHUD)(NSString*) = ^(NSString* text) {
            self.hud = [[objc_getClass("TFNHUD") alloc] initWithText:text];
            [self.hud show];
        };
        void (^dismissHUD)(void) = ^{
            [self.hud hide];
        };

        // Every download runs through FFmpeg: plain mp4s are stream-copied,
        // GIFs are palette-encoded, HLS-only resolutions are re-encoded with
        // VideoToolbox. The output path is appended to args; progress comes
        // from the processed time measured against the video duration.
        NSString* downloadingText = [[BHTBundle sharedBundle]
            localizedStringForKey:@"DOWNLOAD_LIVE_ACTIVITY_DOWNLOADING"];
        void (^ffmpegDownload)(NSString*, NSString*, double, void (^)(void)) = ^(
            NSString* args, NSString* ext, double durationMs, void (^completion)(void)) {
            showHUD(downloadingText);
            NSURL* outFile = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                URLByAppendingPathComponent:[NSString
                                                stringWithFormat:@"%@.%@",
                                                                 NSUUID.UUID
                                                                     .UUIDString,
                                                                 ext]];
            [FFmpegKit
                executeAsync:[NSString stringWithFormat:@"%@ %@", args, outFile.path]
                withCompleteCallback:^(FFmpegSession* session) {
                    ReturnCode* returnCode = [session getReturnCode];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        dismissHUD();
                        UINotificationFeedbackGenerator* feedback =
                            [UINotificationFeedbackGenerator new];
                        [feedback prepare];

                        if ([ReturnCode isSuccess:returnCode]) {
                            // Audio files can't save to Photos directly
                            if ([ext isEqualToString:@"m4a"] ||
                                ![BHTSettings boolForKey:@"direct_save"]) {
                                [BHTManager showSaveVC:outFile];
                            } else {
                                [feedback
                                    notificationOccurred:UINotificationFeedbackTypeSuccess];
                                if ([ext isEqualToString:@"gif"])
                                    [BHTManager saveGIF:outFile];
                                else
                                    [BHTManager save:outFile];
                            }
                        } else {
                            [feedback notificationOccurred:UINotificationFeedbackTypeError];
                            UIAlertController* alert = [UIAlertController
                                alertControllerWithTitle:
                                    [[BHTBundle sharedBundle]
                                        localizedTwitterStringForKey:@"ERROR_ALERT_TITLE"]
                                                 message:[[BHTBundle sharedBundle]
                                                             localizedStringForKey:
                                                                 @"UNKNOWN_ERROR"]
                                          preferredStyle:UIAlertControllerStyleAlert];
                            [alert addAction:
                                       [UIAlertAction
                                           actionWithTitle:[[BHTBundle sharedBundle]
                                                               localizedTwitterStringForKey:
                                                                   @"OK_ACTION_LABEL"]
                                                     style:UIAlertActionStyleDefault
                                                   handler:nil]];
                            [TopMostController() presentViewController:alert
                                                              animated:YES
                                                            completion:nil];
                        }
                        if (completion)
                            completion();
                    });
                }
                withLogCallback:nil
                withStatisticsCallback:^(Statistics* statistics) {
                    NSString* detail;
                    if (durationMs > 0) {
                        detail = [BHTManager
                            getDownloadingPercent:MIN([statistics getTime] / durationMs,
                                                      1.0)];
                    } else if ([statistics getSize] > 0) {
                        detail = [NSByteCountFormatter
                            stringFromByteCount:[statistics getSize]
                                     countStyle:NSByteCountFormatterCountStyleFile];
                    } else {
                        return;
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self.hud
                            setText:[NSString stringWithFormat:@"%@ %@", downloadingText,
                                                               detail]];
                    });
                }];
        };

        // Variant builders
        TFNActionItem* (^makeMP4Item)(NSURL*, double, NSString*) =
            ^TFNActionItem*(NSURL* url, double durationMs, NSString* itemTitle) {
                return [objc_getClass("TFNActionItem")
                    actionItemWithTitle:itemTitle
                              imageName:@"arrow_down_circle_stroke"
                                 action:^{
                                     ffmpegDownload(
                                         [NSString stringWithFormat:@"-i %@ -c copy",
                                                                    url.absoluteString],
                                         @"mp4", durationMs, nil);
                                 }];
            };

        TFNActionItem* (^makeAudioItem)(NSURL*, double) = ^TFNActionItem*(
            NSURL* url, double durationMs) {
            return [objc_getClass("TFNActionItem")
                actionItemWithTitle:
                    [[BHTBundle sharedBundle]
                        localizedStringForKey:@"DOWNLOAD_AUDIO_OPTION_TITLE"]
                          imageName:@"arrow_down_circle_stroke"
                             action:^{
                                 ffmpegDownload(
                                     [NSString stringWithFormat:
                                                   @"-i \"%@\" -map 0:a:0 -vn -c:a copy -f mp4",
                                                   url.absoluteString],
                                     @"m4a", durationMs, nil);
                             }];
        };

        TFNActionItem* (^makeGIFItem)(NSURL*, double) = ^TFNActionItem*(
            NSURL* url, double durationMs) {
            return [objc_getClass("TFNActionItem")
                actionItemWithTitle:
                    [[BHTBundle sharedBundle]
                        localizedStringForKey:@"DOWNLOAD_AS_GIF_OPTION_TITLE"]
                          imageName:@"arrow_down_circle_stroke"
                             action:^{
                                 ffmpegDownload(
                                     [NSString
                                         stringWithFormat:@"-i %@ -an -vf "
                                                          @"split[a][b];[a]palettegen["
                                                          @"p];[b][p]paletteuse",
                                                          url.absoluteString],
                                     @"gif", durationMs, nil);
                             }];
        };

        TFNActionItem* (^makeHLSItem)(NSURL*, NSString*, double) = ^TFNActionItem*(
            NSURL* url, NSString* resolution, double durationMs) {
            return [objc_getClass("TFNActionItem")
                actionItemWithTitle:resolution
                          imageName:@"arrow_down_circle_stroke"
                             action:^{
                                 ffmpegDownload(
                                     [NSString
                                         stringWithFormat:
                                             @"-i %@ -vf scale=%@:flags=lanczos -c:v "
                                             @"h264_videotoolbox -b:v 2M -c:a copy",
                                             url.absoluteString, resolution],
                                     @"mp4", durationMs, nil);
                             }];
        };

        // Picks the mp4 variant with the most pixels, or nil if there is none.
        NSURL* (^bestMP4URL)(TFSTwitterEntityMedia*) = ^NSURL*(
            TFSTwitterEntityMedia* media) {
            NSURL* bestURL = nil;
            NSInteger bestPixels = -1;
            for (TFSTwitterEntityMediaVideoVariant* variant in media.videoInfo
                     .variants) {
                NSURL* url =
                    variant.url.length ? [NSURL URLWithString:variant.url] : nil;
                if (!url || ![variant.contentType isEqualToString:@"video/mp4"])
                    continue;

                NSArray<NSString*>* dims =
                    [[BHTManager getVideoQuality:url.absoluteString]
                        componentsSeparatedByString:@"x"];
                NSInteger pixels =
                    dims.count == 2 ? dims[0].integerValue * dims[1].integerValue : 0;
                if (pixels > bestPixels) {
                    bestPixels = pixels;
                    bestURL = url;
                }
            }
            return bestURL;
        };

        // MP4 resolutions come from the tweet. The HLS master playlist can
        // supply the remaining resolutions without opening any media segments.
        void (^buildVariantItems)(TFSTwitterEntityMedia*, void (^)(NSArray*)) = ^(
            TFSTwitterEntityMedia* media, void (^done)(NSArray*)) {
            TFSTwitterEntityMediaVideoInfo* videoInfo = media.videoInfo;
            double durationMs = [videoInfo respondsToSelector:@selector(duration)]
                                    ? videoInfo.duration * 1000.0
                                    : 0.0;
            NSMutableArray<NSURL*>* mp4URLs = [NSMutableArray new];
            NSURL* m3u8URL = nil;
            for (TFSTwitterEntityMediaVideoVariant* variant in videoInfo.variants) {
                NSURL* url =
                    variant.url.length ? [NSURL URLWithString:variant.url] : nil;
                if (!url)
                    continue;

                if ([variant.contentType isEqualToString:@"video/mp4"])
                    [mp4URLs addObject:url];
                else if ([variant.contentType
                             isEqualToString:@"application/x-mpegURL"] &&
                         !m3u8URL)
                    m3u8URL = url;
            }

            if ([BHTSettings boolForKey:@"download_highest_quality"] &&
                media.mediaType == 3 && mp4URLs.count > 0) {
                NSURL* url = bestMP4URL(media);
                done(@[
                    makeMP4Item(url, durationMs,
                                [[BHTBundle sharedBundle]
                                    localizedStringForKey:@"DOWNLOAD_VIDEO_OPTION_TITLE"]),
                    makeAudioItem(url, durationMs)
                ]);
                return;
            }

            void (^presentVariants)(NSArray<NSString*>*, double) = ^(
                NSArray<NSString*>* hlsResolutions, double videoDurationMs) {
                NSMutableArray* items = [NSMutableArray new];
                NSMutableSet<NSString*>* offered = [NSMutableSet new];
                BOOL isGIF = media.mediaType == 2;
                for (NSURL* url in mp4URLs) {
                    NSString* quality = [BHTManager getVideoQuality:url.absoluteString];
                    NSString* itemTitle =
                        isGIF ? [[BHTBundle sharedBundle]
                                    localizedStringForKey:@"DOWNLOAD_AS_MP4_OPTION_TITLE"]
                              : quality;
                    [offered addObject:quality];
                    [items addObject:makeMP4Item(url, videoDurationMs, itemTitle)];
                    if (isGIF)
                        [items addObject:makeGIFItem(url, videoDurationMs)];
                }
                // GIFs are also delivered as MP4, but have no audio track.
                if (!isGIF && mp4URLs.count > 0)
                    [items addObject:makeAudioItem(bestMP4URL(media), videoDurationMs)];
                for (NSString* resolution in hlsResolutions) {
                    if ([offered containsObject:resolution])
                        continue;

                    [offered addObject:resolution];
                    [items addObject:makeHLSItem(m3u8URL, resolution, videoDurationMs)];
                }
                done(items);
            };

            if (!m3u8URL) {
                presentVariants(@[], durationMs);
                return;
            }

            showHUD([[BHTBundle sharedBundle]
                localizedStringForKey:@"FETCHING_PROGRESS_TITLE"]);
            TFNHUD* fetchingHUD = self.hud;
            void (^finishLookup)(NSArray<NSString*>*, double) = ^(
                NSArray<NSString*>* resolutions, double probedDurationMs) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [fetchingHUD hide];
                    if (self.hud == fetchingHUD)
                        presentVariants(resolutions,
                                        probedDurationMs > 0 ? probedDurationMs : durationMs);
                });
            };
            LookupHLSResolutions(m3u8URL, mp4URLs.count > 0, finishLookup);
        };

        // Filter to video/GIF so grouping keys off the real video count, not the
        // raw media count.
        NSMutableArray<TFSTwitterEntityMedia*>* videoEntities =
            [NSMutableArray new];
        for (TFSTwitterEntityMedia* media in mediaEntities) {
            if ([media respondsToSelector:@selector(mediaType)] &&
                [media respondsToSelector:@selector(videoInfo)] &&
                (media.mediaType == 2 || media.mediaType == 3) &&
                media.videoInfo.variants.count > 0) {
                [videoEntities addObject:media];
            }
        }

        void (^presentSheet)(NSString*, NSArray*) = ^(NSString* title, NSArray* items) {
            TFNMenuSheetViewController* sheet =
                [[objc_getClass("TFNMenuSheetViewController") alloc]
                    initWithTitle:title
                      actionItems:items];
            [sheet tfn_presentFromViewController:TopMostController() animated:YES];
        };
        NSString* qualityTitle = [[[BHTBundle sharedBundle]
            localizedStringForKey:@"DOWNLOAD_MENU_TITLE"]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        void (^presentQualitySheet)(NSArray*) = ^(NSArray* items) {
            presentSheet(qualityTitle, items);
        };

        if (videoEntities.count > 1) {
            NSMutableArray* groups = [NSMutableArray new];
            [videoEntities enumerateObjectsUsingBlock:^(TFSTwitterEntityMedia* media,
                                                        NSUInteger idx, BOOL* stop) {
                [groups
                    addObject:[objc_getClass("TFNActionItem")
                                  actionItemWithTitle:
                                      [NSString
                                          stringWithFormat:
                                              [[BHTBundle sharedBundle]
                                                  localizedStringForKey:
                                                      @"DOWNLOAD_VIDEO_NUMBER_TITLE"],
                                              (unsigned long)idx + 1]
                                            imageName:@"arrow_down_circle_stroke"
                                               action:^{
                                                   buildVariantItems(media, presentQualitySheet);
                                               }]];
            }];
            // One-tap entry: download every GIF/video in this post straight
            // to Photos. GIFs become real .gif files, videos stay MP4.
            {
                NSArray<TFSTwitterEntityMedia*>* queue = videoEntities.copy;
                BOOL chinese = [DownloadInlineButton nfb_prefersChinese];
                BOOL hasGIF = NO;
                for (TFSTwitterEntityMedia* media in queue) {
                    if (media.mediaType == 2) {
                        hasGIF = YES;
                        break;
                    }
                }
                NSString* allTitle = hasGIF
                    ? (chinese ? @"一键下载全部动图" : @"Download all GIFs")
                    : [[BHTBundle sharedBundle]
                          localizedStringForKey:@"DOWNLOAD_ALL_VIDEOS_OPTION_TITLE"];

                [groups
                    insertObject:[objc_getClass("TFNActionItem")
                                     actionItemWithTitle:allTitle
                                               imageName:@"arrow_down_circle_stroke"
                                                  action:^{
                                                      [self downloadAllMediaEntities:queue];
                                                  }]
                         atIndex:0];
            }
            presentSheet(downloadTitle, groups);
        } else {
            if (videoEntities.count) buildVariantItems(videoEntities.firstObject, presentQualitySheet);
            else [self downloadAllMediaEntities:@[]];
        }
    } @catch (__unused NSException* ex) {
        UIAlertController* alert = [UIAlertController
            alertControllerWithTitle:
                [[BHTBundle sharedBundle]
                    localizedTwitterStringForKey:@"ERROR_ALERT_TITLE"]
                             message:[[BHTBundle sharedBundle]
                                         localizedStringForKey:@"UNKNOWN_ERROR"]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction
                             actionWithTitle:[[BHTBundle sharedBundle]
                                                 localizedTwitterStringForKey:
                                                     @"OK_ACTION_LABEL"]
                                       style:UIAlertActionStyleDefault
                                     handler:nil]];
        [TopMostController() presentViewController:alert
                                          animated:YES
                                        completion:nil];
    }
}
#pragma mark - One-tap downloads

+ (NSMutableSet*)nfb_activeDownloaders {
    static NSMutableSet* activeDownloaders;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        activeDownloaders = [NSMutableSet new];
    });
    return activeDownloaders;
}

+ (BOOL)nfb_prefersChinese {
    NSString* language = NSLocale.preferredLanguages.firstObject ?: @"";
    return [language hasPrefix:@"zh"];
}

- (NSArray<TFSTwitterEntityMedia*>*)nfb_downloadableEntities:(NSArray*)mediaEntities {
    NSMutableArray<TFSTwitterEntityMedia*>* entities = [NSMutableArray new];
    NSMutableSet<NSString*>* seenURLs = [NSMutableSet new];
    for (id object in mediaEntities ?: @[]) {
        if (![object respondsToSelector:@selector(mediaType)] ||
            ![object respondsToSelector:@selector(videoInfo)]) {
            continue;
        }
        TFSTwitterEntityMedia* media = object;
        if ((media.mediaType != 2 && media.mediaType != 3) ||
            media.videoInfo.variants.count == 0) {
            continue;
        }
        NSURL* url = [self nfb_bestURLForMedia:media];
        if (!url || [seenURLs containsObject:url.absoluteString]) {
            continue;
        }
        [seenURLs addObject:url.absoluteString];
        [entities addObject:media];
    }
    return entities.copy;
}

- (NSURL*)nfb_bestURLForMedia:(TFSTwitterEntityMedia*)media {
    NSURL* bestMP4URL = nil;
    NSInteger bestPixels = -1;
    NSURL* hlsURL = nil;
    for (TFSTwitterEntityMediaVideoVariant* variant in media.videoInfo.variants) {
        NSURL* url = variant.url.length ? [NSURL URLWithString:variant.url] : nil;
        if (!url) {
            continue;
        }
        if ([variant.contentType isEqualToString:@"video/mp4"]) {
            NSArray<NSString*>* dims =
                [[BHTManager getVideoQuality:url.absoluteString]
                    componentsSeparatedByString:@"x"];
            NSInteger pixels =
                dims.count == 2 ? dims[0].integerValue * dims[1].integerValue : 0;
            if (pixels > bestPixels) {
                bestPixels = pixels;
                bestMP4URL = url;
            }
        } else if ([variant.contentType isEqualToString:@"application/x-mpegURL"] &&
                   !hlsURL) {
            hlsURL = url;
        }
    }
    return bestMP4URL ?: hlsURL;
}

- (void)downloadGIFEntity:(id)mediaEntity {
    if (!mediaEntity) {
        return;
    }
    self.nfb_forceGIF = YES;
    [self downloadAllMediaEntities:@[mediaEntity]];
}

- (void)downloadAllMediaEntities:(NSArray*)mediaEntities {
    NSArray<TFSTwitterEntityMedia*>* queue =
        [self nfb_downloadableEntities:mediaEntities];
    BOOL chinese = [DownloadInlineButton nfb_prefersChinese];
    if (queue.count == 0) {
        self.hud = [[objc_getClass("TFNHUD") alloc]
            initWithText:chinese ? @"没有可下载的动图"
                                 : @"No GIFs or videos to download"];
        [self.hud show];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           [self.hud hide];
                       });
        return;
    }

    self.nfb_error = nil;
    self.nfb_frames = 0;
    self.nfb_queue = queue;
    self.nfb_queueIndex = 0;
    self.nfb_successCount = 0;
    self.nfb_failureCount = 0;
    [[DownloadInlineButton nfb_activeDownloaders] addObject:self];
    [self nfb_downloadNextInQueue];
}

- (NSString*)nfb_queueHUDTextWithDetail:(NSString*)detail {
    BOOL chinese = [DownloadInlineButton nfb_prefersChinese];
    NSString* base = [NSString
        stringWithFormat:chinese ? @"下载中 %lu/%lu" : @"Downloading %lu/%lu",
                         (unsigned long)MIN(self.nfb_queueIndex + 1, self.nfb_queue.count),
                         (unsigned long)self.nfb_queue.count];
    return detail.length ? [NSString stringWithFormat:@"%@ · %@", base, detail] : base;
}

- (void)nfb_finishQueue {
    BOOL chinese = [DownloadInlineButton nfb_prefersChinese];
    NSString* text;
    if (self.nfb_queue.count == 1 && self.nfb_error) {
        text = self.nfb_error;
    } else if (self.nfb_queue.count == 1 && self.nfb_frames > 1 && !self.nfb_failureCount) {
        text = [NSString stringWithFormat:chinese ? @"NFB · 已保存 GIF（%lu 帧）" : @"NFB · GIF saved (%lu frames)", (unsigned long)self.nfb_frames];
    } else if (self.nfb_failureCount == 0) {
        text = [NSString stringWithFormat:chinese ? @"已保存 %lu 个到相册"
                                                  : @"Saved %lu to Photos",
                                          (unsigned long)self.nfb_successCount];
    } else {
        text = [NSString
            stringWithFormat:chinese ? @"已保存 %lu 个，失败 %lu 个"
                                     : @"Saved %lu, failed %lu",
                             (unsigned long)self.nfb_successCount,
                             (unsigned long)self.nfb_failureCount];
    }
    if (!self.hud) {
        self.hud = [[objc_getClass("TFNHUD") alloc] initWithText:text];
        [self.hud show];
    } else {
        [self.hud setText:text];
    }

    UINotificationFeedbackGenerator* feedback =
        [UINotificationFeedbackGenerator new];
    [feedback prepare];
    [feedback notificationOccurred:self.nfb_failureCount == 0
                                       ? UINotificationFeedbackTypeSuccess
                                       : UINotificationFeedbackTypeWarning];

    TFNHUD* hud = self.hud;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [hud hide];
                   });
    self.nfb_forceGIF = NO;
    self.nfb_queue = nil;
    [[DownloadInlineButton nfb_activeDownloaders] removeObject:self];
}

- (void)nfb_downloadNextInQueue {
    if (self.nfb_queueIndex >= self.nfb_queue.count) {
        [self nfb_finishQueue];
        return;
    }

    TFSTwitterEntityMedia* media = self.nfb_queue[self.nfb_queueIndex];
    NSURL* url = [self nfb_bestURLForMedia:media];
    if (!url) {
        self.nfb_failureCount++;
        self.nfb_queueIndex++;
        [self nfb_downloadNextInQueue];
        return;
    }

    BOOL isGIF = self.nfb_forceGIF || media.mediaType == 2;
    NSString* ext = isGIF ? @"gif" : @"mp4";
    NSArray *args = isGIF
        ? @[@"-i", url.absoluteString, @"-map", @"0:v:0", @"-an", @"-vf",
            @"split[a][b];[a]palettegen[p];[b][p]paletteuse",
            @"-c:v", @"gif", @"-loop", @"0", @"-f", @"gif"]
        : @[@"-i", url.absoluteString, @"-c", @"copy"];
    double durationMs = [media.videoInfo respondsToSelector:@selector(duration)]
                            ? media.videoInfo.duration * 1000.0
                            : 0.0;
    NSURL* outFile = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString
                                        stringWithFormat:@"%@.%@",
                                                         NSUUID.UUID.UUIDString,
                                                         ext]];

    if (!self.hud) {
        self.hud = [[objc_getClass("TFNHUD") alloc]
            initWithText:[self nfb_queueHUDTextWithDetail:nil]];
        [self.hud show];
    } else {
        [self.hud setText:[self nfb_queueHUDTextWithDetail:nil]];
    }

    BOOL zh = [DownloadInlineButton nfb_prefersChinese];
    __weak typeof(self) weakSelf = self;
    void (^finish)(BOOL, NSUInteger, NSString *) = ^(BOOL ok, NSUInteger frames, NSString *error) {
        [[NSFileManager defaultManager] removeItemAtURL:outFile error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            DownloadInlineButton *owner = weakSelf;
            if (!owner) return;
            if (ok) {
                owner.nfb_successCount++;
                owner.nfb_frames = frames;
            } else {
                owner.nfb_failureCount++;
                owner.nfb_error = error;
            }
            owner.nfb_queueIndex++;
            [owner nfb_downloadNextInQueue];
        });
    };
    [FFmpegKit
        executeWithArgumentsAsync:[args arrayByAddingObject:outFile.path]
        withCompleteCallback:^(FFmpegSession* session) {
            NSUInteger frames = isGIF ? NFBGIFFrames(outFile) : 0;
            if (![ReturnCode isSuccess:[session getReturnCode]] || (isGIF && frames < 2)) {
                finish(NO, 0, isGIF ? (zh ? @"NFB · GIF 转换失败，未保存" : @"NFB · GIF conversion failed") : nil);
                return;
            }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
                PHAssetResourceCreationOptions *options = [PHAssetResourceCreationOptions new];
                options.originalFilename = outFile.lastPathComponent;
                options.uniformTypeIdentifier = isGIF ? @"com.compuserve.gif" : @"public.mpeg-4";
                [request addResourceWithType:isGIF ? PHAssetResourceTypePhoto : PHAssetResourceTypeVideo
                                     fileURL:outFile options:options];
            } completionHandler:^(BOOL success, NSError *error) {
                finish(success, frames, success ? nil : (zh ? @"NFB · 写入相册失败，请检查权限" : @"NFB · Could not save to Photos"));
            }];
        }
        withLogCallback:nil
        withStatisticsCallback:^(Statistics* statistics) {
            NSString* detail = nil;
            if (durationMs > 0) {
                detail = [BHTManager
                    getDownloadingPercent:MIN([statistics getTime] / durationMs, 1.0)];
            } else if ([statistics getSize] > 0) {
                detail = [NSByteCountFormatter
                    stringFromByteCount:[statistics getSize]
                             countStyle:NSByteCountFormatterCountStyleFile];
            }
            if (!detail) {
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                [strongSelf.hud
                    setText:[strongSelf nfb_queueHUDTextWithDetail:detail]];
            });
        }];
}

@end

#pragma mark - NFBDownloadAllInlineButton

@interface NFBDownloadAllInlineButton ()
@property (nonatomic, weak) id account;
@property (nonatomic, weak) id livePipelineTweetManager;
@property (nonatomic) NSUInteger options, displayTextOptions, alternateInlineActionType;
@property (nonatomic) BOOL shouldAppearDisabled, buttonNeedsVisualUpdate;
@property (nonatomic, copy) NSString *customAXActionForAlternativeActionName;
- (void)nfb_applyTint;
- (void)nfb_downloadAll:(UIButton *)sender;
- (void)nfb_showDownloadOptions:(UILongPressGestureRecognizer *)recognizer;
@end

// X queries every button in a row, even when that button has no count.
// Check the host interface once. Never forward arbitrary messages to a dummy object.
static BOOL NFBCompatibleMethods(Class host, Class candidate) {
    unsigned int n = 0;
    Method *list = class_copyMethodList(host, &n);
    BOOL valid = n > 0;
    for (unsigned i=0; i<n && valid; ++i) {
        SEL sel = method_getName(list[i]);
        const char *name = sel_getName(sel);
        if (name[0] == '_' || name[0] == '.' || !strcmp(name,"dealloc")) continue;
        Method impl = class_getInstanceMethod(candidate, sel);
        valid = impl && !strcmp(method_getTypeEncoding(list[i]), method_getTypeEncoding(impl));
    }
    free(list);
    return valid;
}

@implementation NFBDownloadAllInlineButton

+ (BOOL)nfb_supportsInlineHost {
    Class host = NSClassFromString(@"TTAStatusInlineActionButton");
    if (!host) return NO;
    static dispatch_once_t once;
    static BOOL ok;
    dispatch_once(&once, ^{
        ok = NFBCompatibleMethods(host, self) &&
             NFBCompatibleMethods(object_getClass(host), object_getClass(self));
    });
    return ok;
}

// UIControl uses isEnabled. X also asks for enabled directly.
- (BOOL)enabled { return [self isEnabled]; }
- (BOOL)appearsDisabled { return ![self isEnabled] || self.shouldAppearDisabled; }
- (UIButton *)button { return self; }
- (BOOL)displayOverDarkBackground { return NO; }
- (NSUInteger)buttonSize { return 0; }
- (id)animator { return self.buttonAnimator; }
- (NSInteger)showDisabledEducationForReason { return 0; }
- (void)setButtonNeedsVisualUpdate {
    self.buttonNeedsVisualUpdate = YES;
    [self nfb_applyTint];
    [self setNeedsLayout];
}
- (void)didTap { if (![self appearsDisabled]) [self nfb_downloadAll:self]; }
- (void)didTriggerAlternateAction {
    if (![self appearsDisabled]) [self nfb_showDownloadOptions:nil];
}
- (void)didLongPressActionButton:(UILongPressGestureRecognizer *)gesture {
    if (![self appearsDisabled]) [self nfb_showDownloadOptions:gesture];
}
- (void)performNonInteractiveAnimation { [self setNeedsDisplay]; }
- (id)animationTypeForTransitionToSelectedState { return nil; }
- (id)animationTypeForTransitionToUnselectedState { return nil; }
- (UIColor *)buttonHoverColor { return self.tintColor; }
- (UIColor *)titleColorForUIControlState:(NSUInteger)state { return self.tintColor; }
- (UIColor *)tintColorForUIControlState:(NSUInteger)state { return self.tintColor; }
- (UIColor *)selectableInteractiveTintColorForUIControlState:(NSUInteger)state actionTintColor:(UIColor *)color { return color ?: self.tintColor; }
- (BOOL)shouldApplyTintColorToImageForUIControlState:(NSUInteger)state { return YES; }
- (NSString *)buttonImageNameForUIControlState:(NSUInteger)state buttonSize:(NSUInteger)size { return @"arrow_down_circle_stroke"; }
- (UIImageView *)createImageView { return [[UIImageView alloc] initWithImage:self.currentImage]; }
+ (NSString *)buttonImageNameForUIControlState:(NSUInteger)state viewModel:(id)model options:(NSUInteger)options account:(id)account { return @"arrow_down_circle_stroke"; }
+ (BOOL)disablesDisplayOverDarkBackgroundVariantWithViewModel:(id)model account:(id)account { return NO; }
+ (NSUInteger)quoteButtonSize { return 0; }
+ (UIFont *)fontForButtonSize:(NSUInteger)size { return [UIFont systemFontOfSize:13]; }
+ (UIColor *)disabledTintColor { return UIColor.tertiaryLabelColor; }
+ (BOOL)skipsRepeatedWork { return NO; }
+ (void)setSkipsRepeatedWork:(BOOL)value { /* Always refresh reused cells. */ }
+ (void)performActionBarPass:(void (^)(void))pass { if (pass) pass(); }


+ (CGSize)buttonImageSizeUsingViewModel:(id)viewModel
                                options:(NSUInteger)options
                     overrideButtonSize:(id)overrideSize
                                account:(id)account {
    return CGSizeMake(18, 18);
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self nfb_commonInitWithInlineType:131];
    }
    return self;
}

- (instancetype)initWithOptions:(NSUInteger)options
                   overrideSize:(id)overrideSize
                        account:(id)account {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.account = account;
        self.options = options;
        [self nfb_commonInitWithInlineType:131];
    }
    return self;
}

- (instancetype)initWithInlineActionType:(NSUInteger)inlineActionType
                                 options:(NSUInteger)options
                          overrideSize:(id)overrideSize
                               account:(id)account {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.account = account;
        self.options = options;
        [self nfb_commonInitWithInlineType:inlineActionType];
    }
    return self;
}

- (void)nfb_commonInitWithInlineType:(NSUInteger)inlineActionType {
    self.inlineActionType = inlineActionType;
    self.alternateInlineActionType = 6;
    self.displayType = 0;
    self.tintColor = [UIColor colorWithRed:0.43 green:0.43 blue:0.44 alpha:1.0];
    UIImage* image = [UIImage systemImageNamed:@"arrow.down.circle"];
    if (!image) {
        image = [UIImage systemImageNamed:@"arrow.down"];
    }
    [self setImage:image forState:UIControlStateNormal];
    self.accessibilityLabel = @"Download all GIFs";
    [self addTarget:self
                  action:@selector(nfb_downloadAll:)
        forControlEvents:UIControlEventTouchUpInside];

    UILongPressGestureRecognizer* longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(nfb_showDownloadOptions:)];
    longPress.cancelsTouchesInView = YES;
    longPress.minimumPressDuration = 0.45;
    [self addGestureRecognizer:longPress];
}

- (id)_t1_imageNamed:(id)name fitSize:(CGSize)size fillColor:(id)fill {
    return nil;
}

+ (id)_t1_imageNamed:(id)name fitSize:(CGSize)size fillColor:(id)fill {
    return nil;
}

- (void)setTouchInsets:(UIEdgeInsets)touchInsets {
    _touchInsets = touchInsets;
    self.imageEdgeInsets = touchInsets;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    CGRect hitRect = self.bounds;
    UIEdgeInsets insets = UIEdgeInsetsEqualToEdgeInsets(self.hitTestEdgeInsets,
                                                        UIEdgeInsetsZero)
                              ? self.touchInsets
                              : self.hitTestEdgeInsets;
    if (!UIEdgeInsetsEqualToEdgeInsets(insets, UIEdgeInsetsZero)) {
        hitRect = UIEdgeInsetsInsetRect(hitRect, insets);
    }
    return CGRectContainsPoint(hitRect, point);
}

// X batches status updates for every action, including buttons without a counter.
- (void)performCountChanges:(void (^)(void))changes animated:(BOOL)animated {
    if (changes) {
        changes();
    }
}

- (BOOL)rollsCountDigits {
    return NO;
}

- (CGFloat)leadingEdgeInset {
    return 0;
}

- (CGFloat)horizontalLayoutOffset {
    return 0;
}

- (BOOL)shouldShowCount {
    return NO;
}

+ (BOOL)shouldShowCount {
    return NO;
}

- (double)extraWidth {
    return 40.0;
}

+ (double)extraWidth {
    return 40.0;
}

- (double)extraWidthWithStyle {
    return 40.0;
}

+ (double)extraWidthWithStyle {
    return 40.0;
}

- (CGFloat)trailingEdgeInset {
    return 6.0;
}

+ (CGFloat)trailingEdgeInset {
    return 6.0;
}

- (NSUInteger)touchInsetPriority {
    return 2;
}

+ (NSUInteger)touchInsetPriority {
    return 2;
}


+ (NSUInteger)alternateInlineActionType {
    return 6;
}

- (NSUInteger)visibility {
    return 1;
}

+ (NSUInteger)visibility {
    return 1;
}

- (NSString*)actionSheetTitle {
    return nil;
}

- (void)statusDidUpdate:(id)status
                options:(NSUInteger)options
     displayTextOptions:(NSUInteger)displayTextOptions
               animated:(BOOL)animated {
    self.viewModel = status;
    self.options = options;
    self.displayTextOptions = displayTextOptions;
    self.buttonNeedsVisualUpdate = NO;
    [self nfb_applyTint];
}

- (void)statusDidUpdate:(id)status
                options:(NSUInteger)options
     displayTextOptions:(NSUInteger)displayTextOptions
               animated:(BOOL)animated
       featureSwitches:(id)featureSwitches {
    self.viewModel = status;
    self.options = options;
    self.displayTextOptions = displayTextOptions;
    self.buttonNeedsVisualUpdate = NO;
    [self nfb_applyTint];
}

- (void)nfb_applyTint {
    id host = nil;
    if ([self.delegate respondsToSelector:@selector(delegate)]) {
        host = [self.delegate delegate];
    }
    if ([host isKindOfClass:objc_getClass("T1SlideshowStatusView")] ||
        [host isKindOfClass:objc_getClass("T1ImmersiveExploreCardView")]) {
        self.tintColor = UIColor.whiteColor;
    } else {
        self.tintColor = [UIColor colorWithRed:0.43 green:0.43 blue:0.44 alpha:1.0];
    }
}

- (NSArray*)nfb_mediaEntitiesFromObject:(id)object depth:(NSUInteger)depth {
    if (!object || depth > 4) {
        return nil;
    }
    if ([object isKindOfClass:NSArray.class]) {
        return object;
    }
    SEL directSelectors[] = {@selector(representedMediaEntities),
                             @selector(mediaEntities),
                             @selector(media)};
    for (NSUInteger i = 0; i < sizeof(directSelectors) / sizeof(SEL); i++) {
        SEL selector = directSelectors[i];
        if ([object respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            if ([value isKindOfClass:NSArray.class] && [value count] > 0) {
                return value;
            }
        }
    }
    SEL containerSelectors[] = {@selector(entities),
                               @selector(status),
                               @selector(representedStatus),
                               @selector(viewModel)};
    for (NSUInteger i = 0; i < sizeof(containerSelectors) / sizeof(SEL); i++) {
        SEL selector = containerSelectors[i];
        if ([object respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            NSArray* entities = [self nfb_mediaEntitiesFromObject:value depth:depth + 1];
            if (entities.count > 0) {
                return entities;
            }
        }
    }
    return nil;
}

- (void)nfb_collectMediaEntitiesFromView:(UIView*)view
                                  into:(NSMutableArray*)entities {
    if ([view respondsToSelector:@selector(inlineMediaInfos)]) {
        id infos = ((id (*)(id, SEL))objc_msgSend)(view, @selector(inlineMediaInfos));
        if ([infos isKindOfClass:NSArray.class]) {
            for (id info in infos) {
                if ([info respondsToSelector:@selector(mediaEntity)]) {
                    id media = ((id (*)(id, SEL))objc_msgSend)(info,
                                                                @selector(mediaEntity));
                    if (media && ![entities containsObject:media]) {
                        [entities addObject:media];
                    }
                }
            }
        }
    }
    for (UIView* subview in view.subviews) {
        [self nfb_collectMediaEntitiesFromView:subview into:entities];
    }
}

- (NSArray*)nfb_currentMediaEntities {
    NSMutableArray* candidates = [NSMutableArray new];
    if (self.viewModel) {
        [candidates addObject:self.viewModel];
    }
    if (self.delegate) {
        [candidates addObject:self.delegate];
        if ([self.delegate respondsToSelector:@selector(viewModel)]) {
            id viewModel = [self.delegate viewModel];
            if (viewModel) {
                [candidates addObject:viewModel];
            }
        }
        if ([self.delegate respondsToSelector:@selector(delegate)]) {
            id host = [self.delegate delegate];
            if (host) {
                [candidates addObject:host];
            }
        }
    }
    for (id candidate in candidates) {
        NSArray* entities = [self nfb_mediaEntitiesFromObject:candidate depth:0];
        if (entities.count > 0) {
            return entities;
        }
    }

    UIView* ancestor = self.superview;
    while (ancestor && ![ancestor isKindOfClass:UITableViewCell.class] &&
           ![ancestor isKindOfClass:UICollectionViewCell.class]) {
        ancestor = ancestor.superview;
    }
    UIView* root = ancestor ?: self.superview;
    if (root) {
        NSMutableArray* entities = [NSMutableArray new];
        [self nfb_collectMediaEntitiesFromView:root into:entities];
        if (entities.count > 0) {
            return entities;
        }
    }
    return @[];
}

- (void)nfb_downloadAll:(UIButton*)sender {
    if ([self appearsDisabled]) return;
    DownloadInlineButton* downloader = [DownloadInlineButton new];
    [downloader downloadAllMediaEntities:[self nfb_currentMediaEntities]];
}

- (void)nfb_showDownloadOptions:(UILongPressGestureRecognizer*)recognizer {
    if ([self appearsDisabled] || (recognizer && recognizer.state != UIGestureRecognizerStateBegan)) {
        return;
    }
    [self cancelTrackingWithEvent:nil];
    DownloadInlineButton* downloader = [DownloadInlineButton new];
    [downloader presentDownloadOptionsForMediaEntities:[self nfb_currentMediaEntities]];
}

@end

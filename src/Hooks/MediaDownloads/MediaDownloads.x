#import "MediaDownloads.h"

%hook AVURLAsset
- (id)initWithURL:(NSURL*)url options:(NSDictionary*)options {
    CaptureVoiceURL(url, @"AVURLAsset");
    return %orig;
}
%end

// AVAudioPlayer is covered as well as AVURLAsset because the Chat stack no
// longer has to build an AVPlayer to play a short local note.
%hook AVAudioPlayer
- (id)initWithContentsOfURL:(NSURL*)url error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer");
    return %orig;
}
- (id)initWithContentsOfURL:(NSURL*)url
               fileTypeHint:(NSString*)utiString
                      error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer/fileTypeHint");
    return %orig;
}
%end

%hook _TtC6ChatUI26MessageAttachmentAudioView

- (void)layoutSubviews {
    %orig;

    if (![BHTSettings boolForKey:@"download_voice_messages"] ||
        VoiceDownloadLongPressRecognizer(self) != nil) {
        return;
    }

    UILongPressGestureRecognizer* longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(nfb_handleVoiceDownloadLongPress:)];
    longPress.minimumPressDuration = 0.5;
    longPress.numberOfTouchesRequired = 2;
    longPress.cancelsTouchesInView = NO;

    [self addGestureRecognizer:longPress];
    SetVoiceDownloadLongPressRecognizer(self, longPress);
}

// The view overrides -gestureRecognizerShouldBegin: for its own waveform pan
// gesture, and UIKit routes that override through for *every* recognizer
// attached to the view -- ours included. Without this passthrough the long
// press installs cleanly and then never begins.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    if (gestureRecognizer == VoiceDownloadLongPressRecognizer(self)) {
        return YES;
    }
    return %orig;
}

%new
- (void)nfb_handleVoiceDownloadLongPress:(UILongPressGestureRecognizer*)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }

    NSURL* voiceURL = nfbLastCapturedVoiceURL;
    if (voiceURL == nil) {
        return;
    }

    TFNActionItem* downloadItem = [objc_getClass("TFNActionItem")
        actionItemWithTitle:[[BHTBundle sharedBundle]
                                localizedStringForKey:@"DOWNLOAD_ACTIVITY_VIEW_LABEL"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         DownloadVoiceMessage(voiceURL);
                     }];

    TFNMenuSheetViewController* sheet = [[objc_getClass("TFNMenuSheetViewController") alloc]
        initWithActionItems:@[downloadItem]];

    [sheet tfnPresentedCustomPresentFromViewController:topMostController()
                                              animated:YES
                                            completion:nil];
}

%end

// MARK: - Save tweet as an image

%hook TTAStatusInlineShareButton
- (void)didLongPressActionButton:(UILongPressGestureRecognizer*)gestureRecognizer {
    if ([BHTSettings boolForKey:@"tweet_to_image"]) {
        if (gestureRecognizer.state == UIGestureRecognizerStateBegan) {
            UIView* statusView = self.superview;
            while (statusView && ![statusView respondsToSelector:@selector(eventHandler)]) {
                statusView = statusView.superview;
            }

            UIView* tweetView = nil;
            id eventHandler = [(T1StandardStatusView*)statusView eventHandler];
            if ([eventHandler isKindOfClass:UIView.class]) {
                tweetView = eventHandler;
            }

            if (tweetView == nil) {
                UIView* ancestor = self.superview;
                while (ancestor && ![ancestor isKindOfClass:UITableViewCell.class] &&
                       ![ancestor isKindOfClass:UICollectionViewCell.class]) {
                    ancestor = ancestor.superview;
                }
                tweetView = ancestor;
            }

            if (tweetView == nil) {
                return %orig;
            }

            UIImage* tweetImage = imageFromView(tweetView);
            NSData* pngData = UIImagePNGRepresentation(tweetImage);
            NSURL* pngURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                URLByAppendingPathComponent:[NSString
                                                stringWithFormat:@"%@.png", [[NSUUID UUID] UUIDString]]];
            [pngData writeToURL:pngURL atomically:YES];
            [BHTManager showSaveVC:pngURL fromSourceView:self];
            return;
        }
    }
    return %orig;
}
%end

// MARK: - Tweet video download

// _t1_actionItemsForStatus:... is a category method on UIViewController, so the
// hook has to land on the base class to cover every share/action sheet.
%hook UIViewController
- (NSArray*)_t1_actionItemsForStatus:(__unsafe_unretained id)status
                             account:(__unsafe_unretained id)account
                     shareableEntity:(__unsafe_unretained id)shareableEntity
                           entityURL:(__unsafe_unretained id)entityURL
                              source:(__unsafe_unretained id)source
                             options:(NSUInteger)options
                     scribeComponent:(__unsafe_unretained id)scribeComponent
                           doneBlock:(__unsafe_unretained id)doneBlock {
    NSArray* origItems = %orig;

    if (![BHTSettings boolForKey:@"download_videos"] ||
        ![status respondsToSelector:@selector(entities)]) {
        return origItems;
    }

    NSArray* mediaEntities = [[status entities] media];
    BOOL hasVideo = NO;
    // mediaType 2 = GIF, 3 = video
    for (TFSTwitterEntityMedia* media in mediaEntities) {
        if ([media isKindOfClass:%c(TFSTwitterEntityMedia)] &&
            (media.mediaType == 2 || media.mediaType == 3)) {
            hasVideo = YES;
            break;
        }
    }
    if (!hasVideo) {
        return origItems;
    }

    static char downloaderKey;
    DownloadInlineButton* downloader = objc_getAssociatedObject(self, &downloaderKey);
    if (!downloader) {
        downloader = [%c(DownloadInlineButton) new];
        objc_setAssociatedObject(self, &downloaderKey, downloader, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    TFNActionItem* downloadItem = [%c(TFNActionItem)
        actionItemWithTitle:[[BHTBundle sharedBundle] localizedStringForKey:@"DOWNLOAD_VIDEOS_TITLE"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         [downloader presentDownloadOptionsForMediaEntities:mediaEntities];
                     }];

    // One-tap entry next to the original item: no media/format picking,
    // GIFs save as real .gif files and videos as MP4, straight to Photos.
    NSUInteger downloadableCount = 0;
    BOOL hasGIF = NO;
    for (TFSTwitterEntityMedia* media in mediaEntities) {
        if ([media isKindOfClass:%c(TFSTwitterEntityMedia)] &&
            (media.mediaType == 2 || media.mediaType == 3)) {
            downloadableCount++;
            if (media.mediaType == 2) {
                hasGIF = YES;
            }
        }
    }
    NSString* language = NSLocale.preferredLanguages.firstObject ?: @"";
    BOOL chinese = [language hasPrefix:@"zh"];
    NSString* allTitle;
    if (hasGIF) {
        allTitle = downloadableCount > 1
                       ? (chinese ? @"一键下载全部动图" : @"Download all GIFs")
                       : (chinese ? @"一键下载动图" : @"Download GIF");
    } else {
        allTitle = downloadableCount > 1
                       ? [[BHTBundle sharedBundle]
                             localizedStringForKey:@"DOWNLOAD_ALL_VIDEOS_OPTION_TITLE"]
                       : (chinese ? @"一键下载视频" : @"Download video");
    }
    TFNActionItem* downloadAllItem = [%c(TFNActionItem)
        actionItemWithTitle:allTitle
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         [downloader downloadAllMediaEntities:mediaEntities];
                     }];

    NSMutableArray* newItems = origItems ? [origItems mutableCopy] : [NSMutableArray array];
    NSUInteger insertIndex = newItems.count > 0 ? newItems.count - 1 : 0;
    [newItems insertObject:downloadAllItem atIndex:insertIndex];
    [newItems insertObject:downloadItem atIndex:insertIndex + 1];
    return newItems;
}
%end

// MARK: - Long press a GIF to download it

static const void* kNFBGIFLongPressKey = &kNFBGIFLongPressKey;
static const void* kNFBGIFDownloaderKey = &kNFBGIFDownloaderKey;

@interface _TtC21TweetMediaAttachments14MultiMediaView (NFBGIFLongPress)
- (void)nfb_installGIFLongPressIfNeeded;
- (NSArray*)nfb_gifMediaEntities;
- (void)nfb_collectTileFramesFromView:(UIView*)view into:(NSMutableArray<NSValue*>*)frames;
- (TFSTwitterEntityMedia*)nfb_gifMediaEntityAtPoint:(CGPoint)point;
@end

%hook _TtC21TweetMediaAttachments14MultiMediaView

- (void)layoutSubviews {
    %orig;
    [self nfb_installGIFLongPressIfNeeded];
}

- (void)didMoveToWindow {
    %orig;
    [self nfb_installGIFLongPressIfNeeded];
}

%new
- (void)nfb_installGIFLongPressIfNeeded {
    if (![BHTSettings boolForKey:@"download_videos"] ||
        objc_getAssociatedObject(self, kNFBGIFLongPressKey) != nil) {
        return;
    }

    DownloadInlineButton* downloader = [%c(DownloadInlineButton) new];
    UILongPressGestureRecognizer* longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(nfb_handleGIFLongPress:)];
    longPress.minimumPressDuration = 0.45;
    longPress.allowableMovement = 12.0;
    longPress.cancelsTouchesInView = YES;
    longPress.delegate = (id<UIGestureRecognizerDelegate>)downloader;

    [self addGestureRecognizer:longPress];
    objc_setAssociatedObject(self, kNFBGIFLongPressKey, longPress,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kNFBGIFDownloaderKey, downloader,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%new
- (NSArray*)nfb_gifMediaEntities {
    NSMutableArray* entities = [NSMutableArray new];
    if (![self respondsToSelector:@selector(inlineMediaInfos)]) {
        return entities;
    }
    for (TFSTwitterMediaInfo* info in self.inlineMediaInfos) {
        TFSTwitterEntityMedia* media = info.mediaEntity;
        if (media) {
            [entities addObject:media];
        }
    }
    return entities;
}

%new
- (void)nfb_collectTileFramesFromView:(UIView*)view
                               into:(NSMutableArray<NSValue*>*)frames {
    for (UIView* subview in view.subviews) {
        CGRect frame = [subview convertRect:subview.bounds toView:self];
        CGFloat selfArea = CGRectGetWidth(self.bounds) * CGRectGetHeight(self.bounds);
        CGFloat area = CGRectGetWidth(frame) * CGRectGetHeight(frame);
        if (!subview.hidden && subview.alpha > 0.05 &&
            CGRectGetWidth(frame) >= 44.0 && CGRectGetHeight(frame) >= 44.0 &&
            area < selfArea * 0.98 &&
            CGRectIntersectsRect(frame, self.bounds)) {
            BOOL duplicate = NO;
            for (NSValue* value in frames) {
                CGRect existing = value.CGRectValue;
                if (fabs(CGRectGetMinX(existing) - CGRectGetMinX(frame)) < 2.0 &&
                    fabs(CGRectGetMinY(existing) - CGRectGetMinY(frame)) < 2.0 &&
                    fabs(CGRectGetWidth(existing) - CGRectGetWidth(frame)) < 2.0 &&
                    fabs(CGRectGetHeight(existing) - CGRectGetHeight(frame)) < 2.0) {
                    duplicate = YES;
                    break;
                }
            }
            if (!duplicate) {
                [frames addObject:[NSValue valueWithCGRect:frame]];
            }
        }
        [self nfb_collectTileFramesFromView:subview into:frames];
    }
}

%new
- (TFSTwitterEntityMedia*)nfb_gifMediaEntityAtPoint:(CGPoint)point {
    NSArray* entities = [self nfb_gifMediaEntities];
    if (entities.count == 0) {
        return nil;
    }
    if (entities.count == 1) {
        TFSTwitterEntityMedia* media = entities.firstObject;
        return media.mediaType == 2 ? media : nil;
    }

    NSInteger index = -1;

    // Carousel layout: the visible page is the media under the finger.
    NSMutableArray<UIScrollView*>* scrollViews = [NSMutableArray new];
    EnumerateSubviewsRecursively(self, ^(UIView* view) {
        if ([view isKindOfClass:UIScrollView.class] &&
            ((UIScrollView*)view).pagingEnabled &&
            CGRectGetWidth(view.bounds) > 0) {
            [scrollViews addObject:(UIScrollView*)view];
        }
    });
    if (scrollViews.count > 0) {
        UIScrollView* scrollView = scrollViews.firstObject;
        NSInteger page = (NSInteger)llround(scrollView.contentOffset.x /
                                            CGRectGetWidth(scrollView.bounds));
        index = MAX(0, MIN(page, (NSInteger)entities.count - 1));
    }

    // Grid layout: match the touch to a media tile when the tile frames
    // line up with the media count.
    if (index < 0) {
        NSMutableArray<NSValue*>* frames = [NSMutableArray new];
        [self nfb_collectTileFramesFromView:self into:frames];
        if (frames.count == entities.count) {
            [frames sortUsingComparator:^NSComparisonResult(NSValue* a, NSValue* b) {
                CGRect frameA = a.CGRectValue;
                CGRect frameB = b.CGRectValue;
                if (fabs(CGRectGetMinY(frameA) - CGRectGetMinY(frameB)) > 8.0) {
                    return CGRectGetMinY(frameA) < CGRectGetMinY(frameB)
                               ? NSOrderedAscending
                               : NSOrderedDescending;
                }
                return CGRectGetMinX(frameA) < CGRectGetMinX(frameB)
                           ? NSOrderedAscending
                           : NSOrderedDescending;
            }];
            for (NSUInteger i = 0; i < frames.count; i++) {
                if (CGRectContainsPoint(frames[i].CGRectValue, point)) {
                    index = (NSInteger)i;
                    break;
                }
            }
        }
    }

    // Fallback to the usual X media grid shapes.
    if (index < 0) {
        CGFloat width = CGRectGetWidth(self.bounds);
        CGFloat height = CGRectGetHeight(self.bounds);
        if (entities.count == 2) {
            index = width >= height ? (point.x < width / 2.0 ? 0 : 1)
                                    : (point.y < height / 2.0 ? 0 : 1);
        } else if (entities.count == 3) {
            index = point.x < width / 2.0 ? 0 : (point.y < height / 2.0 ? 1 : 2);
        } else if (entities.count == 4) {
            NSInteger column = point.x < width / 2.0 ? 0 : 1;
            NSInteger row = point.y < height / 2.0 ? 0 : 1;
            index = row * 2 + column;
        } else {
            index = (NSInteger)(point.x / MAX(width, 1.0) * entities.count);
            index = MAX(0, MIN(index, (NSInteger)entities.count - 1));
        }
    }

    TFSTwitterEntityMedia* media = entities[index];
    return media.mediaType == 2 ? media : nil;
}

%new
- (void)nfb_handleGIFLongPress:(UILongPressGestureRecognizer*)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    CGPoint point = [recognizer locationInView:self];
    TFSTwitterEntityMedia* media = [self nfb_gifMediaEntityAtPoint:point];
    if (!media) {
        return;
    }

    UIImpactFeedbackGenerator* feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback prepare];
    [feedback impactOccurred];

    DownloadInlineButton* downloader =
        objc_getAssociatedObject(self, kNFBGIFDownloaderKey);
    if (!downloader) {
        downloader = [%c(DownloadInlineButton) new];
        objc_setAssociatedObject(self, kNFBGIFDownloaderKey, downloader,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [downloader downloadMediaEntity:media];
}

%end

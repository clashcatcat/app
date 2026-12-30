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

// MARK: - Confirm a download for the GIF under the finger

@protocol NFBMediaHost <NSObject>
- (NSInteger)numberOfMediaItems;
- (NSInteger)mediaIndexAtPoint:(CGPoint)point;
- (id)mediaInfoAtIndex:(NSInteger)index;
- (UIView *)mediaViewAtIndex:(NSInteger)index;
- (NSArray *)inlineMediaInfos;
- (BOOL)isShowingAd;
@end

static char nfbGIFKey;

static id NFBGIFAtPoint(UIView<NFBMediaHost> *host, CGPoint point) {
    if (!CGRectContainsPoint(host.bounds, point) ||
        ([host respondsToSelector:@selector(isShowingAd)] && host.isShowingAd)) return nil;
    NSArray *infos = [host respondsToSelector:@selector(inlineMediaInfos)] ? host.inlineMediaInfos : nil;
    NSInteger count = [infos isKindOfClass:NSArray.class] ? (NSInteger)infos.count : 0;
    if (!count && [host respondsToSelector:@selector(numberOfMediaItems)]) count = host.numberOfMediaItems;
    if (count < 1 || count > 100) return nil;

    NSInteger index = 0;
    if (count > 1) {
        if ([host respondsToSelector:@selector(mediaIndexAtPoint:)]) {
            index = [host mediaIndexAtPoint:point];
        } else if ([host respondsToSelector:@selector(mediaViewAtIndex:)]) {
            index = -1;
            for (NSInteger i = 0; i < count; i++) {
                UIView *tile = [host mediaViewAtIndex:i];
                if (![tile isKindOfClass:UIView.class] || tile.hidden || tile.alpha < .05 ||
                    ![tile isDescendantOfView:host]) continue;
                if (CGRectContainsPoint(tile.bounds, [host convertPoint:point toView:tile])) {
                    if (index >= 0) return nil;
                    index = i;
                }
            }
        } else return nil;
    }
    if (index < 0 || index >= count) return nil;
    id info = nil;
    if ([infos isKindOfClass:NSArray.class] && index < (NSInteger)infos.count) info = infos[index];
    else if ([host respondsToSelector:@selector(mediaInfoAtIndex:)]) info = [host mediaInfoAtIndex:index];
    TFSTwitterEntityMedia *media = [info respondsToSelector:@selector(mediaEntity)] ? [info mediaEntity] : nil;
    if (![media respondsToSelector:@selector(mediaType)] || media.mediaType != 2 ||
        ![media respondsToSelector:@selector(videoInfo)]) return nil;
    TFSTwitterEntityMediaVideoInfo *video = media.videoInfo;
    return [video respondsToSelector:@selector(variants)] && video.variants.count ? media : nil;
}

// Observe the GIF touch without competing with X's context-menu recognizer.
@interface NFBGIFMenu : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) UIView *host;
@property(nonatomic) CGPoint point;
@property(nonatomic, strong) id media;
@property(nonatomic) NSTimeInterval timestamp;
@end

static __weak NFBGIFMenu *nfbGIFSelection;

@implementation NFBGIFMenu
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    for (UIView *v = touch.view; v && v != gesture.view; v = v.superview) {
        if (objc_getAssociatedObject(v, &nfbGIFKey)) return NO;
    }
    nfbGIFSelection = nil;
    self.media = nil;
    if (![BHTSettings boolForKey:@"download_videos"]) return NO;
    self.host = gesture.view;
    self.point = [touch locationInView:gesture.view];
    self.media = NFBGIFAtPoint((id)self.host, self.point);
    self.timestamp = NSProcessInfo.processInfo.systemUptime;
    if (self.media) nfbGIFSelection = self;
    return NO;
}
@end

static void NFBInstallGIFMenu(UIView *view) {
    if (objc_getAssociatedObject(view, &nfbGIFKey)) return;
    NFBGIFMenu *handler = [NFBGIFMenu new];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:nil action:NULL];
    press.cancelsTouchesInView = NO;
    press.delegate = handler;
    objc_setAssociatedObject(view, &nfbGIFKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [view addGestureRecognizer:press];
}

static UIMenu *NFBAddGIFAction(UIMenu *menu, id media) {
    if (!menu || !media) return menu;
    NSMutableArray *items = [menu.children mutableCopy];
    NSInteger index = NSNotFound;
    for (NSUInteger i = 0; i < items.count; ++i) {
        UIMenuElement *item = items[i];
        if ([item isKindOfClass:UIAction.class] &&
            [((UIAction *)item).identifier isEqual:@"nfb.saveAnimatedGIF"]) return menu;
        if ([item.title localizedCaseInsensitiveContainsString:@"GIF"]) index = i;
    }
    if (index == NSNotFound) {
        for (NSUInteger i = 0; i < items.count; ++i) {
            if (![items[i] isKindOfClass:UIMenu.class]) continue;
            UIMenu *updated = NFBAddGIFAction(items[i], media);
            if (updated == items[i]) continue;
            items[i] = updated;
            return [menu menuByReplacingChildren:items];
        }
        return menu;
    }
    BOOL zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
    UIAction *save = [UIAction actionWithTitle:zh ? @"NFB · 保存为动图" : @"NFB · Save animated GIF"
        image:[UIImage systemImageNamed:@"photo.on.rectangle.angled"] identifier:@"nfb.saveAnimatedGIF"
        handler:^(UIAction *action) {
            [[DownloadInlineButton new] downloadGIFEntity:media];
        }];
    [items insertObject:save atIndex:index];
    return [menu menuByReplacingChildren:items];
}

%hook UIContextMenuConfiguration
+ (instancetype)configurationWithIdentifier:(id<NSCopying>)identifier
                           previewProvider:(UIContextMenuContentPreviewProvider)preview
                            actionProvider:(UIContextMenuActionProvider)provider {
    if (!provider || !NSThread.isMainThread) return %orig;
    NFBGIFMenu *selection = nfbGIFSelection;
    if (!selection || !selection.host.window ||
        NSProcessInfo.processInfo.systemUptime - selection.timestamp > 1.5 ||
        ![BHTSettings boolForKey:@"download_videos"]) return %orig;
    id media = selection.media;
    if (!media || media != NFBGIFAtPoint((id)selection.host, selection.point)) return %orig;
    UIContextMenuActionProvider wrapped = ^UIMenu *(NSArray<UIMenuElement *> *suggestions) {
        return NFBAddGIFAction(provider(suggestions), media);
    };
    return %orig(identifier, preview, wrapped);
}
%end

%hook T1StatusPhotoVideoForwardView
- (void)layoutSubviews {
    %orig;
    NFBInstallGIFMenu((UIView *)self);
}
%end

%hook _TtC21TweetMediaAttachments14MultiMediaView
- (void)didMoveToWindow {
    %orig;
    NFBInstallGIFMenu((UIView *)self);
}
%end

%hook _TtC21TweetMediaAttachments22MultiMediaCarouselView
- (void)didMoveToWindow {
    %orig;
    NFBInstallGIFMenu((UIView *)self);
}
%end

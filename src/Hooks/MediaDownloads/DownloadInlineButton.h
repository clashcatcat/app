//
//  DownloadInlineButton.h
//  NeoFreeBird
//
//  Original author: BandarHelal at 09/04/2022
//  Modified by: actuallyaridan at 27/04/2025
//

@import UIKit;
#import "Core/BHTManager.h"

NS_ASSUME_NONNULL_BEGIN

// Presents the download quality/options sheet for a tweet's media and also
// provides the one-tap download paths used by the inline action button and
// the long-press-on-GIF gesture.
@interface DownloadInlineButton : NSObject

- (void)presentDownloadOptionsForMediaEntities:(NSArray*)mediaEntities;

// Downloads every GIF/video in the list straight to Photos without showing
// the format sheet. GIFs are saved as real .gif files, videos as MP4.
- (void)downloadAllMediaEntities:(NSArray*)mediaEntities;

// Downloads a single GIF/video entity straight to Photos.
- (void)downloadMediaEntity:(id)mediaEntity;

@end

// Inline action-bar button. Tap downloads all GIFs/videos in the post;
// long press opens the original Download media options sheet.
@interface NFBDownloadAllInlineButton : UIButton

@property (nonatomic, weak, nullable) id delegate;
@property (nonatomic, strong, nullable) id viewModel;
@property (nonatomic, strong, nullable) id buttonAnimator;
@property (nonatomic, assign) NSUInteger inlineActionType;
@property (nonatomic, assign) NSUInteger displayType;
@property (nonatomic, assign) UIEdgeInsets hitTestEdgeInsets;
@property (nonatomic, assign) UIEdgeInsets touchInsets;

+ (CGSize)buttonImageSizeUsingViewModel:(nullable id)viewModel
                                options:(NSUInteger)options
                     overrideButtonSize:(nullable id)overrideSize
                                account:(nullable id)account;

- (instancetype)initWithOptions:(NSUInteger)options
                   overrideSize:(nullable id)overrideSize
                        account:(nullable id)account;
- (instancetype)initWithInlineActionType:(NSUInteger)inlineActionType
                                 options:(NSUInteger)options
                          overrideSize:(nullable id)overrideSize
                               account:(nullable id)account;

@property (nonatomic, assign) NSInteger count;
- (void)performCountChanges:(void (^ _Nullable)(void))changes animated:(BOOL)animated;
- (BOOL)rollsCountDigits;
- (CGFloat)leadingEdgeInset;
- (CGFloat)horizontalLayoutOffset;

+ (BOOL)nfb_supportsInlineHost;
- (BOOL)enabled;
- (BOOL)shouldShowCount;
- (double)extraWidth;
- (CGFloat)trailingEdgeInset;
- (NSUInteger)touchInsetPriority;
- (NSUInteger)alternateInlineActionType;
- (NSUInteger)visibility;
- (nullable NSString*)actionSheetTitle;

- (void)statusDidUpdate:(nullable id)status
                options:(NSUInteger)options
     displayTextOptions:(NSUInteger)displayTextOptions
               animated:(BOOL)animated;
- (void)statusDidUpdate:(nullable id)status
                options:(NSUInteger)options
     displayTextOptions:(NSUInteger)displayTextOptions
               animated:(BOOL)animated
       featureSwitches:(nullable id)featureSwitches;

@end

NS_ASSUME_NONNULL_END

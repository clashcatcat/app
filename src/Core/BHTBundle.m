//
//  BHTBundle.m
//  NeoFreeBird
//
//  Created by BandarHelal on 07/08/2022.
//

#import "BHTBundle.h"

#import "EmbeddedResources.h"

static NSURL *NFBStandaloneResources(void) {
    NSData *data = [NSData dataWithBytesNoCopy:(void *)nfbResources length:sizeof(nfbResources) freeWhenDone:NO];
    NSDictionary *files = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
    if (!files.count) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *parent = [[fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"NFB-ed9b527-v1" isDirectory:YES];
    if (!parent) return nil;
    NSURL *dir = [parent URLByAppendingPathComponent:@"BHTwitter.bundle" isDirectory:YES];
    for (NSString *path in files) {
        NSURL *url = [dir URLByAppendingPathComponent:path];
        NSData *content = files[path];
        if ([content isEqualToData:[NSData dataWithContentsOfURL:url]]) continue;
        if (![fm createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] ||
            ![content writeToURL:url atomically:YES]) return nil;
    }
    return dir;
}

@interface BHTBundle ()
@property (nonatomic, strong) NSBundle* mainBundle;
@end

@implementation BHTBundle
+ (instancetype)sharedBundle {
    static BHTBundle* sharedBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSFileManager* fileManager = [NSFileManager defaultManager];
        NSURL* bundlePath = nil;
        if ([fileManager
                fileExistsAtPath:
                    @"/Library/Application Support/BHT/BHTwitter.bundle"]) {
            bundlePath = [NSURL
                fileURLWithPath:@"/Library/Application Support/BHT/BHTwitter.bundle"];
        } else if ([fileManager fileExistsAtPath:@"/var/jb/Library/Application "
                                                 @"Support/BHT/BHTwitter.bundle"]) {
            bundlePath = [NSURL
                fileURLWithPath:
                    @"/var/jb/Library/Application Support/BHT/BHTwitter.bundle"];
        } else {
            bundlePath = [[NSBundle mainBundle] URLForResource:@"BHTwitter"
                                                 withExtension:@"bundle"];
        }

        if (!bundlePath || ![NSBundle bundleWithURL:bundlePath]) {
            bundlePath = NFBStandaloneResources();
        }
        sharedBundle = [[self alloc] initWithBundlePath:bundlePath];
    });
    return sharedBundle;
}
- (instancetype)initWithBundlePath:(NSURL*)bundlePath {
    if (self = [super init]) {
        self.mainBundle = bundlePath ? [NSBundle bundleWithURL:bundlePath] : nil;
    }

    return self;
}

- (NSString*)localizedStringForKey:(NSString*)key {
    NSString* localized = [self.mainBundle localizedStringForKey:key value:key table:nil];
    // Fall back to English for the new profile-date strings in untranslated locales.
    if ([localized isEqualToString:key] && [key hasPrefix:@"ACCOUNT_CREATION_DATE_"]) {
        NSString* path = [self.mainBundle pathForResource:@"en" ofType:@"lproj"];
        NSBundle* english = path ? [NSBundle bundleWithPath:path] : nil;
        localized = [english localizedStringForKey:key value:key table:nil] ?: key;
    }
    return localized ?: key ?: @"";
}

// Fetches one of Twitter's own strings, reusing the app's translations for
// every language. These flow through the terminology rename hook like any app
// string.
- (NSString*)localizedTwitterStringForKey:(NSString*)key {
    static NSBundle* twitterBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString* path =
            [[NSBundle mainBundle] pathForResource:@"Localization_Localization"
                                            ofType:@"bundle"];
        twitterBundle =
            path ? [NSBundle bundleWithPath:path] : [NSBundle mainBundle];
    });
    return [twitterBundle localizedStringForKey:key value:key table:nil];
}
- (NSURL*)pathForFile:(NSString*)fileName {
    return [self.mainBundle URLForResource:fileName withExtension:nil];
}
@end

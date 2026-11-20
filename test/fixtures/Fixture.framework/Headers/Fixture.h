// Test fixture: declarations whose types carry attribute macros, which
// libclang reports as "unexposed" (MacroQualifiedType) types.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol FXProtocol <NSObject>
@property (nullable, strong) id protocolValue API_AVAILABLE(macos(10.10));
@property (nullable, copy) NSURL *protocolURL API_AVAILABLE(macos(10.10));
@end

@interface FXThing : NSObject <FXProtocol>
@property (nullable) void *innerPointer NS_RETURNS_INNER_POINTER;
@property (strong) NSString *availableString API_AVAILABLE(macos(11.0));
@property (readonly) Class swiftUnavailableClass NS_SWIFT_UNAVAILABLE("test");
@property (nullable, strong) id deprecatedObject API_DEPRECATED("test", macos(10.0, 10.15));
@property NSInteger availableNumber API_AVAILABLE(macos(11.0));
- (nullable const char *)innerString NS_RETURNS_INNER_POINTER;
@end

NS_ASSUME_NONNULL_END

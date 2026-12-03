#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Core Data can raise an exception while faulting an external binary attribute.
FOUNDATION_EXPORT NSData * _Nullable RXReadExternalData(NSData * _Nullable (^NS_NOESCAPE read)(void));

NS_ASSUME_NONNULL_END

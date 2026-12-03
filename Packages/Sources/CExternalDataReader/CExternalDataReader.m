#import "CExternalDataReader.h"

NSData *RXReadExternalData(NSData *(^read)(void)) {
    @try {
        return read();
    } @catch (NSException *exception) {
        if ([exception.name isEqualToString:NSInternalInconsistencyException] &&
            [exception.reason hasPrefix:@"External data reference can't find underlying file"]) {
            return nil;
        }
        @throw;
    }
}

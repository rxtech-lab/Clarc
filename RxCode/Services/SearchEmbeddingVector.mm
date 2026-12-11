#import "SearchEmbeddingVector.h"
#import <os/log.h>
#include <new>

NSArray<NSNumber *> * _Nullable RxCodeEmbeddingVector(NLEmbedding *embedding, NSString *text) {
    // Handle allocation exceptions before they unwind into Swift.
    try {
        return [embedding vectorForString:text];
    } catch (const std::bad_alloc &) {
        os_log_error(OS_LOG_DEFAULT, "Natural Language could not allocate an embedding vector");
        return nil;
    }
}

#import <Foundation/Foundation.h>
#import <Network/Network.h>
#include <stdio.h>
static NSString *const GNCNWFrameworkErrorDomain=@"fixture.socket";
enum { GNCNWFrameworkErrorNotConnected=1, GNCNWFrameworkErrorTimedOut=2 };
#include "deadline.inc"
@protocol GNCNWConnection <NSObject>
- (void)sendData:(dispatch_data_t)data context:(nw_content_context_t)context isComplete:(BOOL)complete completionHandler:(void (^)(nw_error_t))handler;
@end
@interface DelayedConnection : NSObject <GNCNWConnection> @end
@implementation DelayedConnection
- (void)sendData:(dispatch_data_t)data context:(nw_content_context_t)context isComplete:(BOOL)complete completionHandler:(void (^)(nw_error_t))handler {
    // Longer than the old five-second limit, but inside Android's BWU drain window.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,6*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{handler(nil);});
}
@end
@interface GNCNWFrameworkSocket : NSObject
@property(nonatomic,strong) id<GNCNWConnection> connection;
- (BOOL)sendData:(dispatch_data_t)data error:(NSError **)error;
@end
@implementation GNCNWFrameworkSocket
#include "socket-send.inc"
@end
int main(void) { @autoreleasepool {
    GNCNWFrameworkSocket *socket=[GNCNWFrameworkSocket new]; NSError *error=nil;
    socket.connection=[DelayedConnection new];
    NSCAssert([socket sendData:dispatch_data_empty error:&error] && !error,@"BWU drain is not a write failure");
    socket.connection=nil;
    NSCAssert(![socket sendData:dispatch_data_empty error:&error] && error.code==GNCNWFrameworkErrorNotConnected,@"closed socket still fails promptly");
    puts("PASS actual TCP write deadline: six-second BWU drain succeeds, disconnected socket fails immediately");
} return 0; }

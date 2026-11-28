#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <mach/mach.h>
#include <atomic>
#include <cassert>
#include <optional>
#include <string>
#include <string_view>
#import "internal/platform/implementation/apple/Mediums/WiFiCommon/GNCNWConnection.h"
#import "internal/platform/implementation/apple/Mediums/WiFiCommon/GNCNWFrameworkSocket.h"
#import "internal/platform/implementation/apple/Log/GNCLogger.h"

// Compile the production stream methods and real socket; only the NW connection is fake.
void GNCLog(const char *, int, GNCLogSeverity, NSString *, ...) {}
static const std::string chunk(65536, '\xa5');
static bool singleCopy;
static uint64_t sent;
@interface FakeConnection : NSObject<GNCNWConnection>
@property(nonatomic) BOOL failRead;
@end
@implementation FakeConnection
- (nw_connection_t)createConnectionWithEndpoint:(nw_endpoint_t)e parameters:(nw_parameters_t)p { return nil; }
- (void)setQueue:(dispatch_queue_t)q {}
- (void)setStateChangedHandler:(nw_connection_state_changed_handler_t)h {}
- (void)start {}
- (void)cancel {}
- (nw_connection_t)nwConnection { return nil; }
- (void)receiveMessageWithMinLength:(uint32_t)n maxLength:(uint32_t)m
                 completionHandler:(void (^)(dispatch_data_t,nw_content_context_t,bool,nw_error_t))h {
    assert(n == chunk.size() && m == n);
    dispatch_data_t data = self.failRead ? nil : dispatch_data_create(chunk.data(), chunk.size(),
        dispatch_get_global_queue(0, 0), DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    h(data, nil, true, nil);
}
- (void)sendData:(dispatch_data_t)d context:(nw_content_context_t)c isComplete:(BOOL)b
    completionHandler:(void (^)(nw_error_t))h {
    assert(dispatch_data_get_size(d) == chunk.size());
    dispatch_data_apply(d, ^bool(dispatch_data_t, size_t offset, const void *p, size_t size) {
        assert(offset + size <= chunk.size() && memcmp(p, chunk.data() + offset, size) == 0);
        return true;
    });
    sent += chunk.size();
    dispatch_async(dispatch_get_main_queue(), ^{ h(nil); });
}
@end
namespace absl { using string_view = std::string_view; }
struct Exception { enum Value { kIo, kSuccess }; Value value; };
struct ByteArray {
    std::string data;
    ByteArray(std::string &&s) : data(std::move(s)) {}
    ByteArray(const char *p, size_t n) : data(p, n) {}
};
template<class T> struct ExceptionOr {
    std::optional<T> result;
    ExceptionOr(T value) : result(std::move(value)) {}
    ExceptionOr(Exception::Value) {}
};
@interface GNCFeatureFlags : NSObject
@property(class, readonly) BOOL singleCopyEnabled;
@end
@implementation GNCFeatureFlags
+ (BOOL)singleCopyEnabled { return singleCopy; }
@end
class WifiLanInputStream {
    GNCNWFrameworkSocket *socket_;
public:
    WifiLanInputStream(GNCNWFrameworkSocket *);
    ExceptionOr<ByteArray> Read(int64_t); Exception Close();
};
class WifiLanOutputStream {
    GNCNWFrameworkSocket *socket_;
public:
    WifiLanOutputStream(GNCNWFrameworkSocket *);
    Exception Write(absl::string_view); Exception Flush(); Exception Close();
};
#include "wifi-streams.inc"
static uint64_t footprint() {
    task_vm_info_data_t vm = {}; mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    assert(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS);
    return vm.phys_footprint;
}
static void checkGrowth(uint64_t start) {
    uint64_t current = footprint();
    if (current >= start + 32ULL * 1024 * 1024) fprintf(stderr, "footprint growth %lld bytes\n", (long long)(current - start));
    assert(current < start + 32ULL * 1024 * 1024 && "chunk buffers retained until transfer ends");
}
int main() { @autoreleasepool {
    setvbuf(stdout, nullptr, _IOLBF, 0);
    static std::atomic<bool> done{false};
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ @autoreleasepool {
        FakeConnection *connection = [FakeConnection new];
        GNCNWFrameworkSocket *socket = [[GNCNWFrameworkSocket alloc] initWithConnection:connection];
        WifiLanOutputStream output(socket); WifiLanInputStream input(socket);
        uint64_t start = footprint();
        // One long-lived worker/pool, like PayloadManager, not a pool around each test iteration.
        for (int i = 0; i < 12288; i++) {
            assert(output.Write(chunk).value == Exception::kSuccess);
            if (i % 1024 == 1023) checkGrowth(start);
        }
        assert(sent == 768ULL * 1024 * 1024);
        printf("PASS Wi-Fi send 768 MiB: footprint growth %lld bytes\n", (long long)(footprint() - start));
        for (bool mode : {false, true}) {
            singleCopy = mode; start = footprint();
            for (int i = 0; i < 2048; i++) {
                auto value = input.Read(chunk.size());
                assert(value.result && value.result->data == chunk);
                if (i % 256 == 255) checkGrowth(start);
            }
            connection.failRead = YES;
            assert(!input.Read(chunk.size()).result);
            connection.failRead = NO;
        }
        assert(output.Flush().value == Exception::kSuccess);
        [socket close];
        assert(output.Write(chunk).value == Exception::kIo && !input.Read(chunk.size()).result);
        assert(output.Close().value == Exception::kSuccess && input.Close().value == Exception::kSuccess);
        puts("PASS Wi-Fi receive: both copy modes, binary bytes, EOF and disconnected errors");
        done = true;
    }});
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.005]];
    assert(done && "memory regression timed out");
} return 0; }

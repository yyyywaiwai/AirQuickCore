#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <atomic>
static std::atomic<int> destroyed{0};
namespace nearby::connections {
class AQBytesReservation { public: ~AQBytesReservation() { ++destroyed; } };
}
#import "connections/swift/NearbyCoreAdapter/Sources/AQBytesReservationHolder.h"
int main() {
  dispatch_queue_t queue = dispatch_queue_create("reservation-fixture", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t started = dispatch_semaphore_create(0);
  dispatch_semaphore_t finish = dispatch_semaphore_create(0);
  @autoreleasepool {
    @autoreleasepool {
      id payload = [NSObject new];
      auto reservation = std::make_shared<nearby::connections::AQBytesReservation>();
      AQAttachReservation(payload, reservation);
      reservation.reset();
      dispatch_async(queue, ^{
        @autoreleasepool {
          dispatch_semaphore_signal(started);
          dispatch_semaphore_wait(finish, DISPATCH_TIME_FOREVER);
          assert(payload != nil);
          assert(destroyed.load() == 0);
        }
      });
    }
    dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    assert(destroyed.load() == 0);
    dispatch_semaphore_signal(finish);
    dispatch_sync(queue, ^{});
  }
  assert(destroyed.load() == 1);
  puts("real ObjC associated reservation survives queued delivery and releases after PASS");
}

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdio.h>

#define GNCLoggerDebug(...) ((void)0)
#define GNCLoggerInfo(...) ((void)0)
typedef uint16_t CBL2CAPPSM;
static const NSTimeInterval kPeripheralConnectTimeout = 10;

@protocol GNCPeripheral <NSObject>
@property(nonatomic, readonly) NSUUID *identifier;
@property(nonatomic, weak) id peripheralDelegate;
- (void)openL2CAPChannel:(CBL2CAPPSM)psm;
@end
@interface AQPeripheral : NSObject <GNCPeripheral>
@property(nonatomic, readonly) NSUUID *identifier;
@property(nonatomic, weak) id peripheralDelegate;
@end
@implementation AQPeripheral
- (void)openL2CAPChannel:(CBL2CAPPSM)psm { (void)psm; }
- (instancetype)init {
  if ((self = [super init])) _identifier = [NSUUID UUID];
  return self;
}
@end

typedef void (^GNCOpenL2CAPStreamCompletionHandler)(id stream, NSError *error);
typedef void (^GNCStopScanningCompletionHandler)(NSError *error);
typedef GNCStopScanningCompletionHandler GNCStartScanningCompletionHandler;
typedef void (^GNCRequestDisconnectionHandler)(id<GNCPeripheral> peripheral);
static NSUInteger clientsCreated;
@interface CBL2CAPChannel : NSObject
@property(nonatomic, strong) NSInputStream *inputStream;
@property(nonatomic, strong) NSOutputStream *outputStream;
@end
@implementation CBL2CAPChannel @end
@interface GNCBLEL2CAPStream : NSObject
@property(nonatomic, copy) dispatch_block_t closedBlock;
- (instancetype)initWithClosedBlock:(dispatch_block_t)closed inputStream:(NSInputStream *)input outputStream:(NSOutputStream *)output;
- (void)tearDown;
@end
@implementation GNCBLEL2CAPStream
- (instancetype)initWithClosedBlock:(dispatch_block_t)closed inputStream:(NSInputStream *)input outputStream:(NSOutputStream *)output {
  if ((self = [super init])) _closedBlock = [closed copy]; return self;
}
- (void)tearDown {}
@end
@interface GNCBLEL2CAPClient : NSObject
@property(nonatomic) NSUInteger generation;
@property(nonatomic, strong) CBL2CAPChannel *l2CAPChannel;
@property(nonatomic, strong) GNCBLEL2CAPStream *l2CAPStream;
@property(nonatomic, copy) GNCRequestDisconnectionHandler requestDisconnectionHandler;
@property(nonatomic, strong) id<GNCPeripheral> peripheral;
@property(nonatomic, readonly) dispatch_queue_t queue;
@property(nonatomic, copy) GNCOpenL2CAPStreamCompletionHandler completionHandler;
- (void)openL2CAPChannelWithPSM:(uint16_t)psm peripheral:(id<GNCPeripheral>)peripheral completionHandler:(GNCOpenL2CAPStreamCompletionHandler)completionHandler;
- (instancetype)initWithRequestDisconnectionHandler:(GNCRequestDisconnectionHandler)handler;
- (void)disconnect;
- (void)closeL2CAPChannel;
- (void)gnc_peripheral:(id<GNCPeripheral>)peripheral didOpenL2CAPChannel:(CBL2CAPChannel *)channel error:(NSError *)error;
@end
@implementation GNCBLEL2CAPClient
- (instancetype)initWithRequestDisconnectionHandler:(GNCRequestDisconnectionHandler)handler {
  if ((self = [super init])) {
    clientsCreated++; _requestDisconnectionHandler = [handler copy];
    _queue = dispatch_queue_create("aq-l2cap-client-disconnection", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}
#include "client-disconnect.inc"
#include "client-open.inc"
#include "client-did-open.inc"
#include "client-close.inc"
@end

@protocol GNCCentralManager <NSObject>
- (void)cancelPeripheralConnection:(id<GNCPeripheral>)peripheral;
@end
@interface AQCentral : NSObject <GNCCentralManager>
@property(nonatomic, strong) NSMutableArray<id<GNCPeripheral>> *cancellations;
@property(nonatomic) NSUInteger nilCancellations;
@property(nonatomic) NSUInteger pauses;
- (void)stopScan;
- (void)cancelPeripheralConnection:(id<GNCPeripheral>)peripheral;
@end
@implementation AQCentral
- (void)stopScan { _pauses++; }
- (instancetype)init {
  if ((self = [super init])) _cancellations = [NSMutableArray array];
  return self;
}
- (void)cancelPeripheralConnection:(id<GNCPeripheral>)peripheral {
  if (peripheral) [_cancellations addObject:peripheral];
  else _nilCancellations++;
}
@end

@interface GNCBLEMedium : NSObject {
  dispatch_queue_t _queue;
  AQCentral *_centralManager;
  GNCBLEL2CAPClient *_l2capClient;
  NSMutableDictionary<NSUUID *, GNCOpenL2CAPStreamCompletionHandler> *_l2capStreamCompletionHandlers;
  uint16_t _l2capPSM;
  NSMutableSet *_scanningServiceUUIDs;
  id _advertisementFoundHandler;
}
@property(nonatomic, readonly) dispatch_queue_t queue;
@property(nonatomic, readonly) AQCentral *central;
@property(nonatomic, readonly) GNCBLEL2CAPClient *client;
@property(nonatomic, strong) NSMutableArray<id<GNCPeripheral>> *connections;
@property(nonatomic) NSUInteger resumes;
@property(nonatomic, readonly) NSSet *scanServices;
@property(nonatomic, readonly) id scanHandler;
- (void)pauseMediumScanning:(GNCStopScanningCompletionHandler)completionHandler;
- (void)resumeMediumScanning:(GNCStartScanningCompletionHandler)completionHandler;
- (void)updateScanningState;

- (void)openL2CAPChannelWithPSM:(uint16_t)psm peripheral:(id<GNCPeripheral>)peripheral
            completionHandler:(GNCOpenL2CAPStreamCompletionHandler)completionHandler;
- (void)connectToPeripheral:(id<GNCPeripheral>)peripheral withTimeout:(NSTimeInterval)timeout
                   options:(NSDictionary *)options timeoutCallback:(void (^)(NSError *))callback;
@end
@implementation GNCBLEMedium
- (instancetype)init {
  if ((self = [super init])) {
    _queue = dispatch_queue_create("aq-l2cap-disconnection", DISPATCH_QUEUE_SERIAL);
    _centralManager = [AQCentral new];
    _l2capStreamCompletionHandlers = [NSMutableDictionary dictionary];
    _connections = [NSMutableArray array];
    _scanningServiceUUIDs = [NSMutableSet setWithObject:@"service"];
    _advertisementFoundHandler = [NSObject new];
  }
  return self;
}
- (void)updateScanningState { _resumes++; }
- (NSSet *)scanServices { return _scanningServiceUUIDs; }
- (id)scanHandler { return _advertisementFoundHandler; }
- (dispatch_queue_t)queue { return _queue; }
- (AQCentral *)central { return _centralManager; }
- (GNCBLEL2CAPClient *)client { return _l2capClient; }
- (void)connectToPeripheral:(id<GNCPeripheral>)peripheral withTimeout:(NSTimeInterval)timeout
                   options:(NSDictionary *)options timeoutCallback:(void (^)(NSError *))callback {
  dispatch_assert_queue(_queue);
  NSCAssert(timeout == kPeripheralConnectTimeout && options && callback, @"production connection setup");
  [_connections addObject:peripheral];
}
#include "medium-open.inc"
#include "medium-pause.inc"
#include "medium-resume.inc"
@end

int main(void) {
  @autoreleasepool {
    GNCBLEMedium *medium = [GNCBLEMedium new];
    AQPeripheral *a = [AQPeripheral new], *b = [AQPeripheral new];
    id savedHandler=medium.scanHandler; NSSet *savedServices=[medium.scanServices copy];
    __block NSUInteger scanCompletions=0;
    [medium pauseMediumScanning:^(NSError *error) { NSCAssert(!error, @"pause"); scanCompletions++; }];
    dispatch_sync(medium.queue, ^{});
    [medium resumeMediumScanning:^(NSError *error) { NSCAssert(!error, @"resume"); scanCompletions++; }];
    dispatch_sync(medium.queue, ^{});
    NSCAssert(scanCompletions==2 && medium.central.pauses==1 && medium.resumes==1 &&
              medium.scanHandler==savedHandler && [medium.scanServices isEqual:savedServices],
              @"Wi-Fi upgrade pause/resume retains discovery callbacks and services");
    puts("PASS real BLE pause/resume preserves discovery for the next transfer");

    GNCOpenL2CAPStreamCompletionHandler completion = ^(id stream, NSError *error) {
      (void)stream; (void)error;
    };
    [medium openL2CAPChannelWithPSM:11 peripheral:a completionHandler:completion];
    dispatch_sync(medium.queue, ^{});
    GNCBLEL2CAPClient *firstClient = medium.client;
    [medium openL2CAPChannelWithPSM:22 peripheral:b completionHandler:completion];
    dispatch_sync(medium.queue, ^{});
    NSCAssert(clientsCreated == 1 && medium.client == firstClient, @"same client reused for A then B");
    NSCAssert(([medium.connections isEqualToArray:@[a, b]]), @"real method connects A then B");

    // Deliver B close, a delayed A close, then B close again through the real retained callback.
    for (AQPeripheral *peripheral in @[b, a, b]) {
      firstClient.requestDisconnectionHandler(peripheral);
      dispatch_sync(medium.queue, ^{});
      if (medium.central.cancellations.lastObject != peripheral) {
        fputs("FAIL real L2CAP disconnection callback canceled the first peer, not its argument\n", stderr);
        return 1;
      }
    }
    NSCAssert(([medium.central.cancellations isEqualToArray:@[b, a, b]]), @"callbacks preserve peer identity and order");
    puts("PASS real L2CAP open callback: B close cancels B; delayed A close cancels only A");

    NSObject *otherDelegate = [NSObject new];
    for (AQPeripheral *peripheral in @[a, b]) {
      AQPeripheral *other = peripheral == a ? b : a;
      peripheral.peripheralDelegate = firstClient;
      other.peripheralDelegate = otherDelegate;
      firstClient.peripheral = peripheral;
      NSUInteger cancellationsBefore = medium.central.cancellations.count;
      [firstClient disconnect];
      [firstClient disconnect];
      dispatch_sync(firstClient.queue, ^{});
      dispatch_sync(medium.queue, ^{});
      if (medium.central.cancellations.lastObject != peripheral || firstClient.peripheral ||
          peripheral.peripheralDelegate || other.peripheralDelegate != otherDelegate) {
        fputs("FAIL real L2CAP disconnect must clear its original delegate and preserve the other peer\n", stderr);
        return 2;
      }
      if (medium.central.cancellations.count != cancellationsBefore + 1 || medium.central.nilCancellations) {
        fprintf(stderr, "FAIL repeated real disconnect delivered %lu nil cancellation(s) or an extra peer cancellation\n",
                (unsigned long)medium.central.nilCancellations);
        return 3;
      }
    }
    puts("PASS real L2CAP disconnect: original peer and delegate cleared; other peer untouched");
    __block NSUInteger busy = 0;
    GNCOpenL2CAPStreamCompletionHandler rejected = ^(id stream, NSError *error) {
      NSCAssert(!stream && error, @"busy lookup rejects without touching the transfer"); busy++;
    };
    [firstClient openL2CAPChannelWithPSM:11 peripheral:a completionHandler:completion];
    dispatch_sync(firstClient.queue, ^{});
    [firstClient openL2CAPChannelWithPSM:22 peripheral:b completionHandler:rejected];
    [firstClient openL2CAPChannelWithPSM:33 peripheral:a completionHandler:rejected];
    dispatch_sync(firstClient.queue, ^{});
    NSCAssert(busy == 2 && firstClient.peripheral == a && a.peripheralDelegate == firstClient,
              @"same-peer and other-peer discovery preserve the live channel");
    [firstClient disconnect]; dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    [firstClient openL2CAPChannelWithPSM:22 peripheral:b completionHandler:completion];
    dispatch_sync(firstClient.queue, ^{});
    NSCAssert(firstClient.peripheral == b && b.peripheralDelegate == firstClient, @"next transfer opens after cleanup");
    [firstClient disconnect]; dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    puts("PASS real L2CAP open: concurrent discovery cannot replace a live transfer; retry opens after cleanup");

    NSUInteger cancellationsBefore = medium.central.cancellations.count;
    id delegateA = a.peripheralDelegate, delegateB = b.peripheralDelegate;
    [firstClient disconnect];
    [firstClient disconnect];
    dispatch_sync(firstClient.queue, ^{});
    dispatch_sync(medium.queue, ^{});
    if (medium.central.cancellations.count != cancellationsBefore || medium.central.nilCancellations ||
        firstClient.peripheral || a.peripheralDelegate != delegateA || b.peripheralDelegate != delegateB) {
      fputs("FAIL empty real disconnect must not emit callbacks or alter either peer\n", stderr);
      return 3;
    }
    puts("PASS empty/repeated real L2CAP disconnect: no nil callback or extra cancellation");
    CBL2CAPChannel *channel = [CBL2CAPChannel new];
    channel.inputStream = [NSInputStream inputStreamWithData:NSData.data];
    channel.outputStream = [NSOutputStream outputStreamToMemory];
    for (AQPeripheral *nextPeripheral in @[a, b]) {
    [firstClient openL2CAPChannelWithPSM:11 peripheral:a completionHandler:completion];
    dispatch_sync(firstClient.queue, ^{ [firstClient gnc_peripheral:a didOpenL2CAPChannel:channel error:nil]; });
    dispatch_block_t staleClose = firstClient.l2CAPStream.closedBlock;
    [firstClient disconnect]; dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    [firstClient openL2CAPChannelWithPSM:22 peripheral:nextPeripheral completionHandler:completion];
    dispatch_sync(firstClient.queue, ^{ [firstClient gnc_peripheral:nextPeripheral didOpenL2CAPChannel:channel error:nil]; });
    GNCBLEL2CAPStream *liveStream = firstClient.l2CAPStream;
    cancellationsBefore = medium.central.cancellations.count;
    staleClose(); staleClose();
    dispatch_sync(firstClient.queue, ^{}); dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    NSCAssert(firstClient.peripheral == nextPeripheral && firstClient.l2CAPStream == liveStream && medium.central.cancellations.count == cancellationsBefore,
              @"duplicate delayed stream closure cannot close the next transfer");
    if (nextPeripheral != a) dispatch_sync(firstClient.queue, ^{ [firstClient gnc_peripheral:a didOpenL2CAPChannel:nil error:[NSError errorWithDomain:@"fixture" code:1 userInfo:nil]]; });
    dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    NSCAssert(firstClient.peripheral == nextPeripheral && firstClient.l2CAPStream == liveStream, @"stale open error cannot disconnect new peer");
    liveStream.closedBlock();
    dispatch_sync(firstClient.queue, ^{}); dispatch_sync(firstClient.queue, ^{}); dispatch_sync(medium.queue, ^{});
    NSCAssert(!firstClient.peripheral && medium.central.cancellations.count == cancellationsBefore + 1, @"current stream still disconnects exactly once");
    }
    puts("PASS real L2CAP stream callbacks: duplicate old EOF/error preserves next transfer and current close still works");
  }
  return 0;
}


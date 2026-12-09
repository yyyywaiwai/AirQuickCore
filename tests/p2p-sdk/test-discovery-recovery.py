#!/usr/bin/env python3
"""Run production advertisement fallback, Apple decoding and peer-to-peer setup."""
from pathlib import Path
import os
import subprocess
import tempfile
root = Path(__file__).resolve().parents[2]
sdk = Path(os.environ.get('AQ_NEARBY_SDK', root / '.build/nearby-sdk-product'))
def method(source, marker):
    start = source.index(marker)
    body = source.index('{', start)
    depth, end = 1, body + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]
ble = (sdk / 'connections/implementation/mediums/ble.cc').read_text()
start = ble.index('  auto& aqFlags = NearbyFlags::GetInstance();', ble.index('void Ble::ProcessFetchGattAdvertisementsRequest('))
end = ble.index('  os_log(OS_LOG_DEFAULT, "AQBLE-DIAG:gatt_fetch', start)
branch = ble[start:end]
read_status = ble.split('  // An empty GATT read must remain retryable, not poison this header forever.\n', 1)[1].split('\n}', 1)[0] if '  // An empty GATT read must remain retryable' in ble else 'advertisement_read_result.RecordLastReadStatus(read_success);'
cpp = r'''
#include <cassert>
#include <optional>
#include <string>
#include <vector>
#define OS_LOG_DEFAULT 0
#define os_log(...) ((void)0)
namespace config_package_nearby::nearby_connections_feature {
constexpr int kAirQuickExperimentalL2capAdvertisementFetch=0, kEnableBleL2cap=1, kRefactorBleL2cap=2;
}
struct NearbyFlags { static NearbyFlags& GetInstance() { static NearbyFlags f; return f; } bool GetBoolFlag(int) { return true; } };
struct Result {
 bool cached=false, success=false; int records=0;
 std::vector<int> GetAdvertisements() { return cached ? std::vector<int>{1} : std::vector<int>{}; }
 bool HasAdvertisement(int) { return cached; }
 void AddAdvertisement(int, const std::string&) { cached=true; }
 void RecordLastReadStatus(bool ok) { success=ok; ++records; }
};
std::optional<std::string> reply;
int probes=0, gatt=0;
std::optional<std::string> AQFetchL2capAdvertisement(int,int,int,const std::string&,int*) { ++probes; return reply; }
void fetch(Result& advertisement_read_result, int psm=1) {
 int medium_=0, peripheral=0, alarm_executor_=0;
 std::vector<std::string> interesting_service_ids={"NearbySharing"};
''' + branch + r'''
 ++gatt;
 advertisement_read_result.RecordLastReadStatus(true);
}
void finishGatt(Result& advertisement_read_result, bool read_success) {
''' + read_status + r'''
}
int main() {
 Result empty; finishGatt(empty,true); assert(!empty.success);
 Result populated; populated.cached=true; finishGatt(populated,true); assert(populated.success);
 finishGatt(populated,false); assert(!populated.success);
 Result failed; reply=std::nullopt; fetch(failed);
 assert(probes==1 && gatt==1 && failed.success && failed.records==1);
 Result valid; reply="valid"; fetch(valid);
 assert(probes==2 && gatt==1 && valid.cached && valid.success);
 Result noPsm; fetch(noPsm,0); assert(probes==2 && gatt==2);
}
'''
medium = (sdk / 'internal/platform/implementation/apple/Mediums/BLE/GNCBLEMedium.m').read_text()
base64 = sdk / 'internal/platform/implementation/apple/Mediums/BLE/NSData+GNCWebSafeBase64.m'
framework = (sdk / 'internal/platform/implementation/apple/Mediums/WiFiCommon/GNCNWFramework.m').read_text()
browse_changes = framework.split('[browseResultWrapper getChangesFrom:old_result to:new_result];', 1)[1].split('}];', 1)[0]
objc = r'''
#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <Network/Network.h>
#define GNCLoggerError(...) ((void)0)
@interface NSData (Decode)
- (instancetype)initWithWebSafeBase64EncodedString:(NSString *)s;
- (instancetype)initWithBase85EncodedString:(NSString *)s;
@end
@implementation NSData (UnusedBase85)
- (instancetype)initWithBase85EncodedString:(NSString *)s { return nil; }
@end
@interface GNCFeatureFlags : NSObject
+ (BOOL)dctEnabled;
@end
@implementation GNCFeatureFlags
+ (BOOL)dctEnabled { return NO; }
@end
@interface Decoder : NSObject {
 dispatch_queue_t _queue;
 NSArray<CBUUID *> *_scanningServiceUUIDs;
}
- (NSDictionary *)decodeAdvertisementData:(NSDictionary *)data;
- (void)run;
@end
@implementation Decoder
''' + method(medium, '- (NSDictionary<CBUUID *, NSData *> *)decodeAdvertisementData:') + r'''
- (void)run {
 _queue=dispatch_queue_create("decode", DISPATCH_QUEUE_SERIAL);
 CBUUID *fef3=[CBUUID UUIDWithString:@"FEF3"], *other=[CBUUID UUIDWithString:@"1234"];
 _scanningServiceUUIDs=@[fef3];
 dispatch_sync(_queue, ^{
  NSData *apple=[@"fixture" dataUsingEncoding:NSUTF8StringEncoding], *android=[@"android" dataUsingEncoding:NSUTF8StringEncoding];
  NSString *name=[apple base64EncodedStringWithOptions:0];
  for (NSDictionary *service in @[@{}, @{other:android}, @{fef3:[NSData data]}]) {
   NSDictionary *decoded=[self decodeAdvertisementData:@{CBAdvertisementDataServiceDataKey:service,
    CBAdvertisementDataLocalNameKey:name, CBAdvertisementDataServiceUUIDsKey:@[other,fef3]}];
   NSCAssert([decoded[fef3] isEqual:apple], @"Apple name survives empty/unrelated data and UUID order");
   if (service[other]) NSCAssert([decoded[other] isEqual:android], @"preserve unrelated data");
  }
  NSDictionary *wire=@{CBAdvertisementDataServiceDataKey:@{fef3:android}, CBAdvertisementDataLocalNameKey:name,
   CBAdvertisementDataServiceUUIDsKey:@[fef3]};
  NSCAssert([[self decodeAdvertisementData:wire][fef3] isEqual:android], @"real service data wins");
  NSCAssert([[self decodeAdvertisementData:@{}] count]==0, @"empty packet");
  NSDictionary *invalid=@{CBAdvertisementDataLocalNameKey:@"%%%", CBAdvertisementDataServiceUUIDsKey:@[fef3]};
  NSCAssert([[self decodeAdvertisementData:invalid] count]==0, @"malformed name");
 });
}
@end
@interface GNCNWFramework : NSObject
@property BOOL peer;
- (instancetype)initWithPeerToPeer:(BOOL)peer;
@end
@implementation GNCNWFramework
- (instancetype)initWithPeerToPeer:(BOOL)peer { if ((self=[super init])) _peer=peer; return self; }
@end
struct WifiLanMedium { GNCNWFramework *medium_; WifiLanMedium(); };
''' + method((sdk / 'internal/platform/implementation/apple/wifi_lan.mm').read_text(), 'WifiLanMedium::WifiLanMedium()') + r'''
static BOOL GNCExtractServiceFromBrowseResult(NSString *result, NSString **name, NSDictionary **records) {
 if (!result) return NO;
 *name = result; *records = @{}; return YES;
}
static NSString *events(nw_browse_result_change_t change, NSString *old_result, NSString *new_result) {
 NSMutableString *events = [NSMutableString string];
 auto serviceLostHandler = ^(NSString *name, NSDictionary *records) { [events appendFormat:@"-%@", name]; };
 auto serviceFoundHandler = ^(NSString *name, NSDictionary *records) { [events appendFormat:@"+%@", name]; };
''' + browse_changes + r'''
 return events;
}
int main() { @autoreleasepool {
 auto txt = nw_browse_result_change_txt_record_changed, iface = nw_browse_result_change_interface_added;
 NSCAssert([events(txt | iface, @"old", @"new") isEqual:@"-old+new"], @"refresh LAN hint on combined TXT/interface change");
 NSCAssert([events(nw_browse_result_change_result_added, nil, @"new") isEqual:@"+new"], @"added");
 NSCAssert([events(nw_browse_result_change_result_removed, @"old", nil) isEqual:@"-old"], @"removed");
 NSCAssert([events(iface, @"old", @"new") isEqual:@""], @"unchanged TXT");
 [[Decoder new] run];
 WifiLanMedium wifi; NSCAssert(wifi.medium_.peer, @"LAN also includes peer-to-peer");
 puts("PASS production Apple advertisement decoding and peer-to-peer setup");
} }
'''
# Both probe types must use a distinct CBCentralManager-owned peripheral, not a
# delegate on the active transfer's object. Late callbacks must be invalidated.
bridge = (sdk / 'internal/platform/implementation/apple/ble_medium.mm').read_text()
with tempfile.TemporaryDirectory() as tmp:
    tmp=Path(tmp)
    (tmp/'check.cc').write_text(cpp)
    subprocess.run(['xcrun','clang++','-std=c++17',str(tmp/'check.cc'),'-o',str(tmp/'cpp')],check=True)
    subprocess.run([str(tmp/'cpp')],check=True)
    (tmp/'check.mm').write_text(objc)
    subprocess.run(['xcrun','clang++','-x','objective-c++','-std=c++17','-fobjc-arc','-fblocks','-I',str(sdk),
                    str(tmp/'check.mm'),str(base64),'-framework','Foundation','-framework','CoreBluetooth',
                    '-framework','Network','-o',str(tmp/'objc')],check=True)
    subprocess.run([str(tmp/'objc')],check=True)
for marker in ('std::unique_ptr<api::ble::GattClient> BleMedium::ConnectToGattServer(',
               'std::unique_ptr<api::ble::BleL2capSocket> BleMedium::ConnectOverL2cap('):
    body = method(bridge, marker)
    for anchor in ('[[GNCBLEMedium alloc] init]', 'aqRetrieveProbePeripheral:', '(id)probePeripheral == (id)peripheral',
                   '[completionLock lock]', 'if (expired)', 'aqCancelProbePeripheral:', 'objc_setAssociatedObject'):
        assert anchor in body, (marker, anchor)
assert 'read_success && !advertisement_read_result.GetAdvertisements().empty()' in ble
assert 'objc_setAssociatedObject(stream,' not in bridge, 'probe must not retain its stream owner cyclically'
print('PASS production L2CAP failure -> GATT, valid L2CAP short circuit, isolated probe guards')

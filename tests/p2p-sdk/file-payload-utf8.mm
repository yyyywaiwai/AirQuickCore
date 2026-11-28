#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string>

// Only the SDK conversion method is production code; capture its C++ arguments.
struct InputFile {
    std::string path;
    explicit InputFile(std::string value) : path(value) {}
};
struct Payload {
    int64_t id = 0;
    std::string folder, name, path;
    Payload() = default;
    Payload(int64_t i, std::string f, std::string n, InputFile file) : id(i), folder(f), name(n), path(file.path) {}
};
@interface GNCFilePayload : NSObject
@property(nonatomic) int64_t identifier;
@property(nonatomic, copy) NSURL *fileURL;
@property(nonatomic, copy) NSString *parentFolder;
@property(nonatomic, copy) NSString *fileName;
- (Payload)toCpp;
@end
@implementation GNCFilePayload
#include "file-conversion.inc"
@end

static NSStringEncoding asciiDefault(id, SEL) { return NSASCIIStringEncoding; }
int main() { @autoreleasepool {
    // iOS may default to a non-Unicode encoding; macOS commonly defaults to UTF-8.
    Method method = class_getClassMethod(NSString.class, @selector(defaultCStringEncoding));
    IMP previous = method_setImplementation(method, (IMP)asciiDefault);
    NSCAssert([@"日本語" cStringUsingEncoding:NSString.defaultCStringEncoding] == nullptr, @"reproduce iOS conversion failure");
    GNCFilePayload *file = [GNCFilePayload new]; file.identifier = 42;
    for (NSString *name in @[@"large.bin", @"大容量テスト.bin", @"動画📱.mov", @"cafe\u0301.txt"]) {
        file.fileName = name; file.parentFolder = @"共有フォルダ";
        file.fileURL = [NSURL fileURLWithPath:[@"/tmp/日本語" stringByAppendingPathComponent:name]];
        Payload payload = [file toCpp];
        NSCAssert(payload.id == 42 && payload.path == file.fileURL.fileSystemRepresentation &&
                  payload.name == name.UTF8String && payload.folder == file.parentFolder.UTF8String, @"UTF-8 preserved");
    }
    file.parentFolder = @"";
    NSCAssert([file toCpp].folder.empty(), @"empty relative folder remains valid");
    file.parentFolder = @".";
    Payload payload = [file toCpp];
    NSCAssert(payload.id == 42 && payload.folder.empty(), @"dot relative folder serializes empty");
    file.parentFolder = @"共有フォルダ/写真";
    payload = [file toCpp];
    NSCAssert(payload.folder == file.parentFolder.UTF8String, @"nested relative folder remains unchanged");
    file.fileName = nil;
    NSCAssert([file toCpp].id == 0, @"missing name produces invalid payload instead of a crash");
    file.fileName = @"valid.bin"; file.parentFolder = nil;
    NSCAssert([file toCpp].id == 0, @"missing folder fails closed");
    file.parentFolder = @""; file.fileURL = nil;
    NSCAssert([file toCpp].id == 0, @"missing local URL fails closed");
    method_setImplementation(method, previous);
    puts("PASS file payload UTF-8 conversion (ASCII-default runtime, Japanese, emoji, combining marks, missing fields)");
} return 0; }

#import <Foundation/Foundation.h>
#include <cassert>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

using nearby::connections::AQIngressPolicy;
static bool exists(int directory, const char *name) {
  struct stat value{}; return fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0;
}
int main() { @autoreleasepool {
  for (bool publish : {false, true}) {
    char directory[] = "/tmp/aq-publication-owner-XXXXXX";
    assert(mkdtemp(directory));
    int fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); assert(fd >= 0);
    auto policy = AQIngressPolicy::Create(1, fd, directory, {{7, 3, "approved"}});
    assert(policy && policy->RetainForPublication() && !policy->RetainForPublication());
    GNCIncomingPayloadLease *owner = [[GNCIncomingPayloadLease alloc] initWithPolicy:policy];
    assert(![owner verifyCommittedPayloadID:8]);
    assert([owner writeApprovedBytesPayloadID:7 data:[@"abc" dataUsingEncoding:NSUTF8StringEncoding]]);
    assert(![owner writeApprovedBytesPayloadID:7 data:[NSData data]]);
    assert(![owner acknowledgePublishedPayloadIDs:@[@7]]);
    policy->MarkSucceeded(7);
    assert(![owner acknowledgePublishedPayloadIDs:@[@YES]]);
    assert(![owner acknowledgePublishedPayloadIDs:@[@7.0]]);
    assert((![owner acknowledgePublishedPayloadIDs:@[@7, @7]]));
    assert(![owner acknowledgePublishedPayloadIDs:@[@8]]);
    if (publish) assert([owner acknowledgePublishedPayloadIDs:@[@7]]);
    assert(exists(fd, "approved"));
    owner = nil;
    assert(!policy->VerifyCommitted(7) && !policy->AcknowledgePublished({7}));
    assert(exists(fd, "approved") == publish);
    if (publish) assert(unlinkat(fd, "approved", 0) == 0);
    close(fd); assert(rmdir(directory) == 0);
  }
  puts("real publication lease: one-shot owner, SDK success, ACK validation, deinit cleanup PASS");
} }

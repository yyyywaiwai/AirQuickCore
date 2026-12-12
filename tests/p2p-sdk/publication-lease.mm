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
  {
    using nearby::connections::AQContentKind;
    char directory[] = "/tmp/aq-folders-XXXXXX";
    assert(mkdtemp(directory));
    int fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); assert(fd >= 0);
    for (auto bad : {"../", "/absolute", ".", "a/../b", "a//b", "a\\b", "a/", "C:/drive"}) {
      assert(!AQIngressPolicy::Create(1, fd, directory, {{1, 1, "x", AQContentKind::kFile, bad}}));
    }
    auto policy = AQIngressPolicy::Create(1, fd, directory, {
        {1, 1, "same", AQContentKind::kFile, "Album (2024)/A"},
        {2, 1, "same", AQContentKind::kFile, "Album (2024)/B"},
        {3, 1, "outside", AQContentKind::kFile, "Album (2024)/link"}});
    assert(policy && !exists(fd, "Album (2024)"));
    auto first = policy->Claim(1, 1, false);
    assert(first && first->Write("a") && first->Finish());
    assert(first->path() == std::string(directory) + "/Album (2024)/A/same");
    assert(policy->WriteApprovedBytes(2, "b") && policy->VerifyCommitted(2));
    assert(exists(fd, "Album (2024)/A/same") && exists(fd, "Album (2024)/B/same"));
    assert(!symlinkat("..", fd, "Album (2024)/link"));
    assert(!policy->Claim(3, 1, false) && !exists(fd, "outside"));
    policy->Revoke();
    assert(!exists(fd, "Album (2024)/A/same") && !exists(fd, "Album (2024)/B/same"));
    assert(!unlinkat(fd, "Album (2024)/link", 0));
    for (auto path : {"Album (2024)/A", "Album (2024)/B", "Album (2024)"}) assert(!unlinkat(fd, path, AT_REMOVEDIR));
    close(fd); assert(!rmdir(directory));
  }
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

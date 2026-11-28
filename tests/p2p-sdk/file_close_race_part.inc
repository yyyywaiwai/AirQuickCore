#include "internal/platform/implementation/shared/file.h"
#include <unistd.h>
static void RunFileCloseRace() {
  char path[] = "/tmp/aq-input-close.XXXXXX";
  int fd = mkstemp(path); assert(fd >= 0);
  std::string data(8 * 1024 * 1024, 'x');
  assert(write(fd, data.data(), data.size()) == static_cast<ssize_t>(data.size())); close(fd);
  for (int attempt = 0; attempt < 256; ++attempt) {
    auto input = nearby::shared::IOFile::CreateInputFile(path);
    std::atomic<bool> started{false};
    std::thread reader([&] {
      started.store(true);
      for (int chunk = 0; chunk < 128; ++chunk) {
        auto result = input->Read(65536);
        if (!result.ok() || result.result().Empty()) break;
        assert(result.result().size() <= 65536);
      }
    });
    std::thread closer([&] {
      while (!started.load()) std::this_thread::yield();
      assert(input->Close().Ok()); assert(input->Close().Ok());
    });
    reader.join(); closer.join();
    assert(!input->Read(1).ok());
  }
  assert(unlink(path) == 0);
  puts("real shared InputFile concurrent Read/Close, repeated close and post-close read PASS (256 attempts)");
}

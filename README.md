# CarPlay Sidebar Auto-Hide

Tested on iPhone 11 with iOS 16.3.1

## Installation

Requires a rootless jailbreak on iOS 16, an A12 or newer iPhone, and PreferenceLoader.

1. Download the `.deb` from [Releases](https://github.com/andrewf6785/carplay_sidebar_hide/releases/latest) on your iPhone.
2. Open it in Sileo or Filza and install it.
3. Respring, then connect to CarPlay.

To turn it on or off, go to **Settings > Auto-Hide CarPlay Sidebar**.

## Build from source (Windows)

Requires [TheosWin](https://github.com/CacheW/TheosWin) with the iOS 16.5 SDK, Python and Git Bash. Run everything in Git Bash.

1. Set up LLVM 24 (only needed once):

   ```sh
   T=~/.theos-lld-arm64e
   mkdir -p $T/llvm24 $T/bin
   curl -fLo $T/llvm.tar.xz https://commondatastorage.googleapis.com/chromium-browser-clang/Win/clang-llvmorg-24-init-22876-g87a9299d-5.tar.xz
   tar -xJf $T/llvm.tar.xz -C $T/llvm24
   cp $T/llvm24/bin/clang-cl.exe $T/llvm24/bin/clang.exe
   cp $T/llvm24/bin/lld-link.exe $T/bin/ld64.lld.exe
   ```

2. Build the package:

   Download the code and open its folder:

   ```sh
   git clone https://github.com/andrewf6785/carplay_sidebar_hide.git
   cd carplay_sidebar_hide
   ```

   Tell the build where Theos is, and stop Git Bash from rewriting iPhone paths as Windows ones. Repeat this in each new Git Bash window. Change the first line if Theos is installed somewhere else:

   ```sh
   export THEOS=~/.theos/theos
   export MSYS2_ARG_CONV_EXCL="-install_name;-dylib_install_name;/Library;/var;/usr"
   ```

   Build the `.deb`, which is saved in `packages/`:

   ```sh
   make package FINALPACKAGE=1
   ```

   Check that it's signed and laid out correctly. It should end with `ALL CHECKS PASSED`:

   ```sh
   python tools/checkdeb.py packages/*.deb
   ```

3. Copy the `.deb` to your iPhone and install it as described above.

# Basstok native clients

This source archive contains Basstok for iPhone, iPad and Android, along with the [Basstok API contract for this source revision](docs/openapi.json). The live service publishes its own current [Basstok API contract](https://basstok.com/openapi.json). `SOURCE-MANIFEST.json` records the SHA-256 and size of each exported file.

## Store build source

The default branch combines the iPhone, iPad and Android client source for the builds listed below. Each tag preserves the source snapshot for its platform’s build.

- [iPhone and iPad 1.0.6 (201), Internal TestFlight](https://github.com/basstok/clients/tree/ios-1.0.6-201-source)
- [Android 1.0.15 (19), Google Play Internal](https://github.com/basstok/clients/tree/android-1.0.15-19-source)

## License

Basstok's first-party client code and build documentation are available under the [MIT License](LICENSE). Keep the copyright and license notice when redistributing substantial portions, including in closed-source forks. Third-party dependencies and distributor-supplied artwork retain their own terms. The project and service names, logos, icons and trademarks remain subject to their applicable rights. See the [artwork notices](ASSET-NOTICES.md).

## iPhone and iPad

Use an Apple silicon Mac with Xcode 27.2 (27B52) and its iOS 27.2 SDK (24B8118). The deployment target is iOS and iPadOS 18. Install Python 3.12 or later, CMake 3.31 or later, Ninja, make, Perl and patch. Use Xcode’s selected developer directory or set `DEVELOPER_DIR` to your Xcode installation. From the archive root:

```sh
python3 scripts/build_phone_dependencies.py --client-only --target ios-simulator-arm64
python3 scripts/build_numbering.py --target ios-simulator-arm64
mkdir -p .build
cp apple/Basstok/Resources/Info.plist .build/PublicFreeInfo.plist
plutil -insert BasstokPublicFreeRelease -bool YES .build/PublicFreeInfo.plist
xcodebuild -project apple/Basstok.xcodeproj -scheme Basstok -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/ios \
  -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO \
  BASSTOK_APP_INFOPLIST="$PWD/.build/PublicFreeInfo.plist" build
```

The Simulator `.app` is in `.build/ios/Build/Products/Release-iphonesimulator`. To compile for an unsigned device build, prepare both dependencies with `--target ios-arm64` and use `generic/platform=iOS`. Installing on a device requires your own signing and provisioning. A different App ID, team or entitlement set can affect the Share extension, app groups, associated domains, push, App Attest and StoreKit. Installed Apple SDK and plugin behavior applies.

The native dependency build also fetches the pinned Picomemo source for the private messaging transport. It verifies the source and patch digests. The application bundles the Picomemo and HACL notices alongside its existing dependency notices.

## Android

Install JDK 17 or later with support for the pinned Gradle and Android Gradle Plugin. Install Python 3.12 or later, Ninja, make, Perl and patch. In the [Android SDK](https://developer.android.com/studio) install `platforms;android-37.2`, `build-tools;37.0.0` and the NDK and CMake versions in `android/native-toolchain.properties`. The shell must see `cmake` and `ninja`. Point `ANDROID_HOME` to your SDK and run from the archive root:

```sh
cmake_version="$(sed -n 's/^android_cmake_version=//p' android/native-toolchain.properties)"
export PATH="$ANDROID_HOME/cmake/$cmake_version/bin:$PATH"
ndk="$ANDROID_HOME/ndk/$(sed -n 's/^android_ndk_version=//p' android/native-toolchain.properties)"
python3 scripts/build_phone_dependencies.py --client-only --target android-arm64 --ndk "$ndk"
python3 scripts/build_phone_dependencies.py --client-only --target android-x86_64 --ndk "$ndk"
./android/gradlew -p android :app:assembleDebug
./android/gradlew -p android :app:bundleRelease
```

The Android build emits a locally debug-signed APK at `android/app/build/outputs/apk/debug/` and an unsigned AAB at `android/app/build/outputs/bundle/release/`. Fork releases use their own signing and distribution. Firebase is optional at build time. Play Integrity, Google Play Billing and Firebase features depend on server and platform registration for the specific installed package and signing identity.

Android 8–11 uses the pinned Conscrypt Android provider for the encrypted Messages TLS connection. Android 12 and later use the platform provider. Conscrypt and BoringSSL retain their original terms in `android/app/src/main/assets/omemo-notices/`.

## Release evidence

A store release record, when provided, identifies the distribution build by platform, version and build number and identifies the exact uploaded IPA or AAB and matching source archive by SHA-256. Compare the archive hash before extraction and individual file hashes afterward. The record establishes provenance when obtained from the publisher’s authenticated release channel. The stores can re-sign, thin or transform the uploaded package. Local builds use your platform SDKs, dependency resolution, configuration, signing identity, and paths. Byte-for-byte reproduction of store packages has not been established.

The public client sources and API contract do not grant access to Basstok infrastructure. Admission, messaging, mail, phone service and paid features remain subject to the API's authorization and platform registrations.

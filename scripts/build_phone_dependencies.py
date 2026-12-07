#!/usr/bin/env python3
"""Pinned static SIP dependencies; no app, worker, or provider integration.

Run --target host for Linux link/init and loopback SIP transaction checks. Cross builds only link:
--target android-arm64 / android-x86_64 --ndk /absolute/NDK (API 26), or --target ios-arm64 /
ios-simulator-arm64 on Xcode (iOS 18). Requires Python 3.12+, CMake 3.25+,
Ninja, make, Perl and C/C++ compilers. Archives/sources are shared in
.cache/phone-dependencies; each target retains libraries, licenses, log and
hashed receipt. No upstream SIP CLI is built. The host-only call probe is opt-in;
building it does not place a call or establish live carrier/device proof.
"""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import tarfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
INPUTS = ROOT / "native/phone"
LIBRE_PATCH = INPUTS / "patches/libre-single-flow.patch"
BARESIP_PATCH = INPUTS / "patches/baresip-mandatory-sdes.patch"
TARGETS = ("host", "android-arm64", "android-x86_64", "ios-arm64", "ios-simulator-arm64")
CHECKS = ("phone_smoke", "phone_signaling_test", "phone_registration_test", "phone_pinned_flow_test", "phone_endpoint_test")
HOST_CHECKS = (*CHECKS, "phone_endpoint_probe")
RESERVE = 4 * 1024**3


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def input_hashes(target=None):
    sources = sorted(INPUTS.rglob("*"))
    if target and target.startswith("ios-"):
        sources.extend(sorted((ROOT / "native/omemo").rglob("*")))
    return {str(path): digest(path) for path in [Path(__file__), *sources] if path.is_file()}


def source_root(cache):
    identity = hashlib.sha256((INPUTS / "dependencies.json").read_bytes() +
                              LIBRE_PATCH.read_bytes() + BARESIP_PATCH.read_bytes()).hexdigest()
    return cache / "sources" / identity


def patch_libre(destination):
    result = subprocess.run(["patch", "--batch", "--forward", "--fuzz=0", "-p1", "-i", str(LIBRE_PATCH)],
                            cwd=destination, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise RuntimeError("Pinned libre patch failed: " + (result.stdout + result.stderr)[-4096:])


def patch_baresip(destination):
    result = subprocess.run(["patch", "--batch", "--forward", "--fuzz=0", "-p1", "-i", str(BARESIP_PATCH)],
                            cwd=destination, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise RuntimeError("Pinned baresip patch failed: " + (result.stdout + result.stderr)[-4096:])


def source_digest(directory):
    state = hashlib.sha256()
    for path in sorted(directory.rglob("*"), key=lambda path: str(path.relative_to(directory))):
        if path.is_symlink():
            raise RuntimeError(f"Unexpected source symlink: {path}")
        if path.is_file():
            state.update(str(path.relative_to(directory)).encode() + b"\0")
            state.update(digest(path).encode())
    return state.hexdigest()


def modules(target):
    if target not in TARGETS:
        raise ValueError(f"Unsupported target: {target}")
    return ["g711", "srtp", "ice", "dtls_srtp"] + (
        ["opensles"] if target.startswith("android-") else
        ["audiounit"] if target.startswith("ios-") else [])


def space(path, extra=0):
    if shutil.disk_usage(path).free < RESERVE + extra:
        raise RuntimeError("Insufficient disk: must preserve 4 GiB free")


def run(command, directory, environment, log, timeout=1800):
    space(directory)
    log.write((json.dumps([str(arg) for arg in command]) + "\n").encode())
    log.flush()
    interrupted = False
    def interrupt(signum, frame):
        nonlocal interrupted
        interrupted = True
    handlers = {signum: signal.signal(signum, interrupt)
                for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    process = None
    try:
        process = subprocess.Popen(command, cwd=directory, env=environment,
                                   stdout=log, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        deadline = time.monotonic() + timeout
        while process.poll() is None:
            if interrupted:
                raise KeyboardInterrupt
            space(directory, 128 * 1024**2)
            if time.monotonic() > deadline:
                raise RuntimeError(f"Command timed out: {command[0]}")
            time.sleep(0.5)
        if interrupted:
            raise KeyboardInterrupt
        if process.returncode:
            raise RuntimeError(f"Command failed ({process.returncode}): {command[0]}")
    finally:
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        for signum, handler in handlers.items():
            signal.signal(signum, handler)


def archive(entry, cache):
    path = cache / (entry["sha256"] + ".tar.gz")
    if not path.exists():
        temporary = path.with_suffix(".partial")
        try:
            with urllib.request.urlopen(entry["url"], timeout=60) as response:
                with temporary.open("wb") as output:
                    total = 0
                    while chunk := response.read(1024**2):
                        total += len(chunk)
                        if total > 100 * 1024**2:
                            raise RuntimeError("Archive exceeds 100 MiB")
                        space(cache, len(chunk))
                        output.write(chunk)
            if digest(temporary) != entry["sha256"]:
                raise RuntimeError("Archive SHA256 mismatch")
            temporary.rename(path)
        finally:
            temporary.unlink(missing_ok=True)
    if digest(path) != entry["sha256"]:
        raise RuntimeError(f"Archive SHA256 mismatch: {path}")
    return path


def extract(path, destination):
    with tarfile.open(path) as bundle:
        members = bundle.getmembers()
        expanded = sum(member.size for member in members)
        if expanded > 800 * 1024**2 or len(members) > 30000:
            raise RuntimeError("Expanded archive exceeds bounds")
        space(destination.parent, expanded + 128 * 1024**2)
        roots = {member.name.split("/")[0] for member in members}
        if len(roots) != 1 or roots & {"", ".", ".."}:
            raise RuntimeError("Archive must have one source root")
        for member in members:
            if member.issym() or member.islnk() or not (member.isfile() or member.isdir()):
                raise RuntimeError("Archive contains non-file entry")
            parts = Path(member.name).parts
            if member.name.startswith("/") or ".." in parts:
                raise RuntimeError("Unsafe archive path")
        staging = destination.with_suffix(".extracting")
        staging.mkdir()
        try:
            bundle.extractall(staging, filter="data")
            (staging / roots.pop()).rename(destination)
        finally:
            shutil.rmtree(staging)


def target_options(target, ndk, environment):
    if target == "host":
        if platform.system() != "Linux" or platform.machine() not in ("aarch64", "x86_64"):
            raise RuntimeError("Host smoke requires Linux aarch64 or x86_64")
        return "linux-aarch64" if platform.machine() == "aarch64" else "linux-x86_64", [], []
    if target in ("android-arm64", "android-x86_64"):
        if not ndk:
            raise RuntimeError("Android requires explicit --ndk /path/to/pinned/NDK")
        ndk = ndk.resolve()
        hosts = list((ndk / "toolchains/llvm/prebuilt").glob("*/bin"))
        if len(hosts) != 1 or not (ndk / "source.properties").is_file():
            raise RuntimeError("Invalid NDK installation")
        environment["ANDROID_NDK_ROOT"] = str(ndk)
        environment["PATH"] = str(hosts[0]) + os.pathsep + environment["PATH"]
        abi = "arm64-v8a" if target == "android-arm64" else "x86_64"
        return target, ["-D__ANDROID_API__=26"], [
            f"-DCMAKE_TOOLCHAIN_FILE={ndk}/build/cmake/android.toolchain.cmake",
            f"-DANDROID_ABI={abi}", "-DANDROID_PLATFORM=android-26"]
    if platform.system() != "Darwin":
        raise RuntimeError("iOS requires a Mac with Xcode and the selected SDK")
    simulator = target == "ios-simulator-arm64"
    sdk = "iphonesimulator" if simulator else "iphoneos"
    sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    environment["CROSS_TOP"] = str(Path(sdk_path).parent.parent)
    environment["CROSS_SDK"] = Path(sdk_path).name
    minimum = "-mios-simulator-version-min=18.0" if simulator else "-miphoneos-version-min=18.0"
    return "iossimulator-arm64-xcrun" if simulator else "ios64-xcrun", [minimum], [
        "-DCMAKE_SYSTEM_NAME=iOS", f"-DCMAKE_OSX_SYSROOT={sdk_path}",
        "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0",
        "-DCMAKE_MACOSX_BUNDLE=OFF",
        "-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=TARGETS, required=True)
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--ndk", type=Path)
    parser.add_argument("--sanitize", action="store_true")
    parser.add_argument("--protocol-checks-only", action="store_true")
    parser.add_argument("--client-only", action="store_true", help="Build only the libraries linked by native clients")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.sanitize and args.target != "host":
        parser.error("--sanitize requires --target host")
    if args.protocol_checks_only and args.target != "host":
        parser.error("--protocol-checks-only requires --target host")
    if args.client_only and args.target == "host":
        parser.error("--client-only requires a mobile target")
    environment = {key: value for key, value in os.environ.items() if key not in {
        "CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "CPATH",
        "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "LIBRARY_PATH", "PKG_CONFIG_PATH",
        "OPENSSL_CONF", "OPENSSL_MODULES", "CMAKE_PREFIX_PATH", "MAKEFLAGS",
        "CMAKE_TOOLCHAIN_FILE", "CROSS_COMPILE", "CONFIGURE_ARGS", "LD_PRELOAD",
        "LD_LIBRARY_PATH", "PKG_CONFIG_SYSROOT_DIR"}}
    environment.update(LC_ALL="C", PKG_CONFIG_LIBDIR="", SOURCE_DATE_EPOCH="1787616000")
    openssl_target, openssl_flags, cmake_flags = target_options(args.target, args.ndk, environment)
    if args.sanitize:
        sanitizer_flags = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"]
        openssl_flags += sanitizer_flags
        cmake_flags += ["-DCMAKE_C_FLAGS=" + " ".join(sanitizer_flags),
                        "-DCMAKE_CXX_FLAGS=" + " ".join(sanitizer_flags)]
        environment.update(ASAN_OPTIONS="detect_leaks=1:halt_on_error=1:strict_init_order=1",
                           UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1")
    cache = ROOT / ".cache/phone-dependencies"
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        build(args, environment, openssl_target, openssl_flags, cmake_flags, cache)


def build(args, environment, openssl_target, openssl_flags, cmake_flags, cache):
    selected_checks = HOST_CHECKS if args.target == "host" and not args.protocol_checks_only else CHECKS
    build_targets = ("basstok_phone_endpoint",) if args.client_only else selected_checks
    apple_secure_messaging = args.target.startswith("ios-")
    if apple_secure_messaging:
        build_targets = (*build_targets, "basstok_omemo")
    output = cache / (args.target + ("-sanitize" if args.sanitize else ""))
    output.mkdir(exist_ok=True)
    receipt = output / "receipt.json"
    receipt.unlink(missing_ok=True)
    log_path = output / "build.log"
    log_path.unlink(missing_ok=True)
    space(cache, 512 * 1024**2)
    for tool in ("perl", "make", "cmake", "ninja", "patch"):
        if not shutil.which(tool, path=environment.get("PATH")):
            raise RuntimeError(f"Missing required build tool: {tool}")
    inputs = input_hashes(args.target)
    manifest = json.loads((INPUTS / "dependencies.json").read_text())
    sources = source_root(cache)
    archives = cache / "archives"
    sources.mkdir(parents=True, exist_ok=True)
    archives.mkdir(exist_ok=True)
    for name, entry in manifest.items():
        packed = archive(entry, archives)
        destination = sources / name
        marker = sources / (name + ".sha256")
        tree_marker = sources / (name + ".tree-sha256")
        if not destination.exists():
            extract(packed, destination)
            if name == "re":
                try:
                    patch_libre(destination)
                except BaseException:
                    shutil.rmtree(destination)
                    raise
            if name == "baresip":
                try:
                    patch_baresip(destination)
                except BaseException:
                    shutil.rmtree(destination)
                    raise
            marker.write_text(entry["sha256"])
            tree_marker.write_text(source_digest(destination))
        if not marker.is_file() or marker.read_text() != entry["sha256"]:
            raise RuntimeError(f"Source pin changed; move aside owned cache: {destination}")
        if not tree_marker.is_file() or tree_marker.read_text() != source_digest(destination):
            raise RuntimeError(f"Source tree changed; move aside owned cache: {destination}")
    provenance = output / "provenance"
    provenance.mkdir(exist_ok=True)
    shutil.copyfile(INPUTS / "dependencies.json", provenance / "dependencies.json")
    shutil.copyfile(LIBRE_PATCH, provenance / LIBRE_PATCH.name)
    shutil.copyfile(BARESIP_PATCH, provenance / BARESIP_PATCH.name)
    for name, entry in manifest.items():
        shutil.copyfile(sources / name / entry["license"], provenance / (name + "-LICENSE"))
    prefix = output / "openssl"
    ssl_build = output / "openssl-build"
    ssl_build.mkdir(exist_ok=True)
    build = output / "build"
    try:
        with log_path.open("wb") as log:
            run(["perl", str(sources / "openssl/Configure"), openssl_target,
                 "no-shared", "no-module", "no-tests", "no-apps", "-fPIC",
                 f"--prefix={prefix}", "--libdir=lib", *openssl_flags], ssl_build, environment, log)
            run(["make", f"-j{args.jobs}", "build_libs"], ssl_build, environment, log)
            run(["make", "install_dev"], ssl_build, environment, log)
            run(["cmake", "-S", str(INPUTS), "-B", str(build), "-G", "Ninja",
                 "-DCMAKE_BUILD_TYPE=" + ("Debug" if args.sanitize else "Release"), f"-DPHONE_TARGET={args.target}",
                 f"-DPHONE_SOURCES={sources}", f"-DPHONE_OPENSSL={prefix}",
                 "-DMODULES=" + ";".join(modules(args.target)),
                 *(["-DPHONE_CLIENT_ONLY=ON"] if args.client_only else ["-UPHONE_CLIENT_ONLY"]), *cmake_flags], output, environment, log)
            run(["cmake", "--build", str(build), "--target", *build_targets,
                 "--parallel", str(args.jobs)], output, environment, log)
            if args.target == "host":
                for check in selected_checks:
                    run([str(build / check)], output, environment, log,
                        timeout=90 if check == "phone_endpoint_test" else 60)
        if input_hashes(args.target) != inputs:
            raise RuntimeError("Phone build inputs changed during execution")
    except Exception:
        print(f"Build failed; bounded command output in {log_path}")
        with log_path.open("rb") as failed_log:
            failed_log.seek(max(0, log_path.stat().st_size - 8192))
            print(failed_log.read().decode("utf-8", errors="replace"))
        raise
    artifacts = [prefix / "lib/libssl.a", prefix / "lib/libcrypto.a",
                 build / "re/libre.a", build / "baresip/libbaresip.a", build / "libbasstok_phone_endpoint.a"]
    if apple_secure_messaging:
        artifacts.append(build / "omemo/libbasstok_omemo.a")
    if not args.client_only:
        artifacts.extend(build / check for check in selected_checks)
        artifacts.extend([build / "libbasstok_sip_bridge.a", build / "libbasstok_sip_registration.a"])
    result = {"target": args.target, "sanitizers": args.sanitize, "modules": modules(args.target), "pins": manifest,
              "completed_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "platform": platform.platform(), "cmake_toolchain_options": cmake_flags,
              "smoke": "passed" if args.target == "host" else "linked-not-executed",
              "scope": "native client static libraries; app linking and execution are separate" if args.client_only else
              "static link, API rejection, module initialization/cleanup, loopback SIP transactions and TLS registration/admission; no live carrier, device or media proof",
              "jobs": args.jobs, "free_bytes": shutil.disk_usage(cache).free,
              "source_trees": {name: (sources / (name + ".tree-sha256")).read_text() for name in manifest},
              "artifacts": {str(path): {"sha256": digest(path), "bytes": path.stat().st_size}
                            for path in artifacts},
              "inputs": inputs,
              "provenance": {path.name: digest(path) for path in provenance.iterdir()},
              "cmake_cache_sha256": digest(build / "CMakeCache.txt"),
              "log_sha256": digest(log_path)}
    if args.ndk:
        result["ndk"] = (args.ndk / "source.properties").read_text()
    receipt.write_text(json.dumps(result, indent=2) + "\n")
    print(f"PHONE_DEPENDENCIES {result['smoke']}: {receipt}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        raise SystemExit(130)
    except (RuntimeError, ValueError, OSError) as error:
        raise SystemExit(str(error))

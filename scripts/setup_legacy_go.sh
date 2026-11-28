#!/bin/bash
# setup_legacy_go.sh — builds a clean local Go 1.26.x legacy-compatible toolchain
# at ~/go-legacy-1.26 from the installed Homebrew Go source without modifying
# system Go.
#
# Patches applied (4 surgical compatibility fallbacks):
#   1. Windows 7: runtime/os_windows.go — ProcessPrng -> advapi32!SystemFunction036
#      (RtlGenRandom) fallback + LoadLibraryExW LOAD_LIBRARY_SEARCH_SYSTEM32 fallback
#      for unpatched Win7 SP1 without KB2533623.
#   2. Windows 7: syscall/dll_windows.go — fallback to LoadLibraryExW(..., 0) only
#      when LOAD_LIBRARY_SEARCH_SYSTEM32 returns ERROR_INVALID_PARAMETER (87).
#   3. Windows 7: internal/syscall/windows/zsyscall_windows.go — ProcessPrng()
#      falls back to advapi32!SystemFunction036 (RtlGenRandom) when bcryptprimitives
#      is absent.
#   4. macOS 11 Big Sur: crypto/x509 (root_darwin.go + security.go + security.s)
#      uses SecTrustGetCertificateCount + SecTrustGetCertificateAtIndex (macOS 10.7-26)
#      instead of macOS 12+ SecTrustCopyCertificateChain, and cmd/link/internal/ld/macho.go
#      sets LC_BUILD_VERSION minos to 11.0.0.
#
# On Windows 10/11 the compiled binary still uses bcryptprimitives!ProcessPrng
# and LOAD_LIBRARY_SEARCH_SYSTEM32 identically to stock Go 1.26.

set -euo pipefail

SRC_GOROOT="$(go env GOROOT)"
GO_VER="$(go env GOVERSION)"
TARGET_DIR="${LUX_LEGACY_GOROOT:-$HOME/go-legacy-1.26}"
MARKER_FILE="$TARGET_DIR/.lux_legacy_patch_v1_${GO_VER}"

if [ -x "$TARGET_DIR/bin/go" ] && [ -f "$MARKER_FILE" ]; then
  echo "==> Legacy Go toolchain already built at $TARGET_DIR ($GO_VER)"
  exit 0
fi

echo "==> Creating local legacy Go toolchain at $TARGET_DIR from $SRC_GOROOT ($GO_VER)..."
rm -rf "$TARGET_DIR"
mkdir -p "$TARGET_DIR"
cp -R "$SRC_GOROOT/." "$TARGET_DIR/"
chmod -R u+w "$TARGET_DIR"

python3 - "$TARGET_DIR" <<'PYEOF'
import pathlib, sys

root = pathlib.Path(sys.argv[1])

def replace_exact(rel_path: str, old: str, new: str):
    p = root / rel_path
    text = p.read_text(encoding="utf-8")
    if old not in text:
        raise RuntimeError(f"Pattern not found in {rel_path}:\n{old[:200]}")
    p.write_text(text.replace(old, new, 1), encoding="utf-8")
    print(f"  patched {rel_path}")

# 1. runtime/os_windows.go — ProcessPrng fallback to RtlGenRandom + LoadLibraryExW fallback
replace_exact(
    "src/runtime/os_windows.go",
    "\t// Use ProcessPrng to generate cryptographically random data.\n\t_ProcessPrng stdFunction\n",
    "\t// Use ProcessPrng (Win8+/10+) with RtlGenRandom (Win7) fallback.\n\t_ProcessPrng  stdFunction\n\t_RtlGenRandom stdFunction\n",
)
replace_exact(
    "src/runtime/os_windows.go",
    "\tbcryptprimitivesdll = [...]uint16{'b', 'c', 'r', 'y', 'p', 't', 'p', 'r', 'i', 'm', 'i', 't', 'i', 'v', 'e', 's', '.', 'd', 'l', 'l', 0}\n",
    "\tadvapi32dll         = [...]uint16{'a', 'd', 'v', 'a', 'p', 'i', '3', '2', '.', 'd', 'l', 'l', 0}\n\tbcryptprimitivesdll = [...]uint16{'b', 'c', 'r', 'y', 'p', 't', 'p', 'r', 'i', 'm', 'i', 't', 'i', 'v', 'e', 's', '.', 'd', 'l', 'l', 0}\n",
)
replace_exact(
    "src/runtime/os_windows.go",
    """func windowsLoadSystemLib(name []uint16) uintptr {
\tconst _LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x00000800
\treturn stdcall(_LoadLibraryExW, uintptr(unsafe.Pointer(&name[0])), 0, _LOAD_LIBRARY_SEARCH_SYSTEM32)
}""",
    """func windowsLoadSystemLib(name []uint16) uintptr {
\tconst _LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x00000800
\th := stdcall(_LoadLibraryExW, uintptr(unsafe.Pointer(&name[0])), 0, _LOAD_LIBRARY_SEARCH_SYSTEM32)
\tif h != 0 {
\t\treturn h
\t}
\t// Fallback for unpatched Windows 7 SP1 without KB2533623 where
\t// LOAD_LIBRARY_SEARCH_SYSTEM32 returns ERROR_INVALID_PARAMETER.
\tif sysDirectoryLen > 0 {
\t\tvar full [512]uint16
\t\ti := 0
\t\tfor j := uintptr(0); j < sysDirectoryLen && i < len(full)-1; j++ {
\t\t\tfull[i] = uint16(sysDirectory[j])
\t\t\ti++
\t\t}
\t\tfor j := 0; j < len(name) && name[j] != 0 && i < len(full)-1; j++ {
\t\t\tfull[i] = name[j]
\t\t\ti++
\t\t}
\t\tfull[i] = 0
\t\treturn stdcall(_LoadLibraryExW, uintptr(unsafe.Pointer(&full[0])), 0, 0)
\t}
\treturn stdcall(_LoadLibraryExW, uintptr(unsafe.Pointer(&name[0])), 0, 0)
}""",
)
replace_exact(
    "src/runtime/os_windows.go",
    """\tbcryptPrimitives := windowsLoadSystemLib(bcryptprimitivesdll[:])
\tif bcryptPrimitives == 0 {
\t\tthrow("bcryptprimitives.dll not found")
\t}
\t_ProcessPrng = windowsFindfunc(bcryptPrimitives, []byte("ProcessPrng\\000"))""",
    """\tif bcryptPrimitives := windowsLoadSystemLib(bcryptprimitivesdll[:]); bcryptPrimitives != 0 {
\t\t_ProcessPrng = windowsFindfunc(bcryptPrimitives, []byte("ProcessPrng\\000"))
\t}
\tif _ProcessPrng == nil {
\t\tif advapi32 := windowsLoadSystemLib(advapi32dll[:]); advapi32 != 0 {
\t\t\t_RtlGenRandom = windowsFindfunc(advapi32, []byte("SystemFunction036\\000"))
\t\t}
\t\tif _RtlGenRandom == nil {
\t\t\tthrow("neither ProcessPrng nor RtlGenRandom found")
\t\t}
\t}""",
)
replace_exact(
    "src/runtime/os_windows.go",
    """//go:nosplit
func readRandom(r []byte) int {
\tn := 0
\tif stdcall(_ProcessPrng, uintptr(unsafe.Pointer(&r[0])), uintptr(len(r)))&0xff != 0 {
\t\tn = len(r)
\t}
\treturn n
}""",
    """//go:nosplit
func readRandom(r []byte) int {
\tn := 0
\tfn := _ProcessPrng
\tif fn == nil {
\t\tfn = _RtlGenRandom
\t}
\tif stdcall(fn, uintptr(unsafe.Pointer(&r[0])), uintptr(len(r)))&0xff != 0 {
\t\tn = len(r)
\t}
\treturn n
}""",
)

# 2. syscall/dll_windows.go — LOAD_LIBRARY_SEARCH_SYSTEM32 fallback on ERROR_INVALID_PARAMETER (87)
replace_exact(
    "src/syscall/dll_windows.go",
    """//go:linkname loadsystemlibrary
func loadsystemlibrary(filename *uint16) (uintptr, Errno) {
\tconst _LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x00000800
\thandle, _, err := SyscallN(uintptr(__LoadLibraryExW), uintptr(unsafe.Pointer(filename)), 0, _LOAD_LIBRARY_SEARCH_SYSTEM32)
\tif handle != 0 {
\t\terr = 0
\t}
\treturn handle, err
}""",
    """//go:linkname loadsystemlibrary
func loadsystemlibrary(filename *uint16) (uintptr, Errno) {
\tconst _LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x00000800
\thandle, _, err := SyscallN(uintptr(__LoadLibraryExW), uintptr(unsafe.Pointer(filename)), 0, _LOAD_LIBRARY_SEARCH_SYSTEM32)
\tif handle == 0 && err == Errno(87) { // ERROR_INVALID_PARAMETER on Win7 without KB2533623
\t\thandle, _, err = SyscallN(uintptr(__LoadLibraryExW), uintptr(unsafe.Pointer(filename)), 0, 0)
\t}
\tif handle != 0 {
\t\terr = 0
\t}
\treturn handle, err
}""",
)

# 3. internal/syscall/windows/zsyscall_windows.go — ProcessPrng fallback to advapi32!SystemFunction036
replace_exact(
    "src/internal/syscall/windows/zsyscall_windows.go",
    """\tprocProcessPrng                       = modbcryptprimitives.NewProc("ProcessPrng")""",
    """\tprocProcessPrng                       = modbcryptprimitives.NewProc("ProcessPrng")
\tprocRtlGenRandom                      = modadvapi32.NewProc("SystemFunction036")""",
)
replace_exact(
    "src/internal/syscall/windows/zsyscall_windows.go",
    """func ProcessPrng(buf []byte) (err error) {
\tvar _p0 *byte
\tif len(buf) > 0 {
\t\t_p0 = &buf[0]
\t}
\tr1, _, e1 := syscall.SyscallN(procProcessPrng.Addr(), uintptr(unsafe.Pointer(_p0)), uintptr(len(buf)))
\tif r1 == 0 {
\t\terr = errnoErr(e1)
\t}
\treturn
}""",
    """func ProcessPrng(buf []byte) (err error) {
\tvar _p0 *byte
\tif len(buf) > 0 {
\t\t_p0 = &buf[0]
\t}
\tvar addr uintptr
\tif procProcessPrng.Find() == nil {
\t\taddr = procProcessPrng.Addr()
\t} else {
\t\taddr = procRtlGenRandom.Addr()
\t}
\tr1, _, e1 := syscall.SyscallN(addr, uintptr(unsafe.Pointer(_p0)), uintptr(len(buf)))
\tif r1 == 0 {
\t\terr = errnoErr(e1)
\t}
\treturn
}""",
)

# 4. macOS 11 Big Sur: crypto/x509 SecTrustGetCertificateCount + SecTrustGetCertificateAtIndex
replace_exact(
    "src/crypto/x509/internal/macos/security.go",
    """//go:cgo_import_dynamic x509_SecTrustCopyCertificateChain SecTrustCopyCertificateChain "/System/Library/Frameworks/Security.framework/Versions/A/Security"

func SecTrustCopyCertificateChain(trustObj CFRef) (CFRef, error) {
\tret := syscall(abi.FuncPCABI0(x509_SecTrustCopyCertificateChain_trampoline), uintptr(trustObj), 0, 0, 0, 0, 0)
\tif ret == 0 {
\t\treturn 0, OSStatus{"SecTrustCopyCertificateChain", int32(ret)}
\t}
\treturn CFRef(ret), nil
}
func x509_SecTrustCopyCertificateChain_trampoline()""",
    """//go:cgo_import_dynamic x509_SecTrustGetCertificateCount SecTrustGetCertificateCount "/System/Library/Frameworks/Security.framework/Versions/A/Security"

func SecTrustGetCertificateCount(trustObj CFRef) int {
\tret := syscall(abi.FuncPCABI0(x509_SecTrustGetCertificateCount_trampoline), uintptr(trustObj), 0, 0, 0, 0, 0)
\treturn int(ret)
}
func x509_SecTrustGetCertificateCount_trampoline()

//go:cgo_import_dynamic x509_SecTrustGetCertificateAtIndex SecTrustGetCertificateAtIndex "/System/Library/Frameworks/Security.framework/Versions/A/Security"

func SecTrustGetCertificateAtIndex(trustObj CFRef, i int) (CFRef, error) {
\tret := syscall(abi.FuncPCABI0(x509_SecTrustGetCertificateAtIndex_trampoline), uintptr(trustObj), uintptr(i), 0, 0, 0, 0)
\tif ret == 0 {
\t\treturn 0, OSStatus{"SecTrustGetCertificateAtIndex", int32(ret)}
\t}
\treturn CFRef(ret), nil
}
func x509_SecTrustGetCertificateAtIndex_trampoline()""",
)
replace_exact(
    "src/crypto/x509/internal/macos/security.s",
    """TEXT ·x509_SecTrustCopyCertificateChain_trampoline(SB),NOSPLIT,$0-0
\tJMP x509_SecTrustCopyCertificateChain(SB)""",
    """TEXT ·x509_SecTrustGetCertificateCount_trampoline(SB),NOSPLIT,$0-0
\tJMP x509_SecTrustGetCertificateCount(SB)
TEXT ·x509_SecTrustGetCertificateAtIndex_trampoline(SB),NOSPLIT,$0-0
\tJMP x509_SecTrustGetCertificateAtIndex(SB)""",
)
replace_exact(
    "src/crypto/x509/root_darwin.go",
    """\tchain := [][]*Certificate{{}}
\tchainRef, err := macos.SecTrustCopyCertificateChain(trustObj)
\tif err != nil {
\t\treturn nil, err
\t}
\tdefer macos.CFRelease(chainRef)
\tfor i := 0; i < macos.CFArrayGetCount(chainRef); i++ {
\t\tcertRef := macos.CFArrayGetValueAtIndex(chainRef, i)
\t\tcert, err := exportCertificate(certRef)
\t\tif err != nil {
\t\t\treturn nil, err
\t\t}
\t\tchain[0] = append(chain[0], cert)
\t}""",
    """\tchain := [][]*Certificate{{}}
\tnumCerts := macos.SecTrustGetCertificateCount(trustObj)
\tfor i := 0; i < numCerts; i++ {
\t\tcertRef, err := macos.SecTrustGetCertificateAtIndex(trustObj, i)
\t\tif err != nil {
\t\t\treturn nil, err
\t\t}
\t\tcert, err := exportCertificate(certRef)
\t\tif err != nil {
\t\t\treturn nil, err
\t\t}
\t\tchain[0] = append(chain[0], cert)
\t}""",
)

# 5. cmd/link/internal/ld/macho.go — set Darwin LC_BUILD_VERSION minos to 11.0.0
replace_exact(
    "src/cmd/link/internal/ld/macho.go",
    "\t\t\t\tversion = 12<<16 | 0<<8 | 0<<0 // 12.0.0",
    "\t\t\t\tversion = 11<<16 | 0<<8 | 0<<0 // 11.0.0 (Big Sur+)",
)
PYEOF

echo "==> Rebuilding Go linker & toolchain in $TARGET_DIR..."
# We only need to rebuild cmd/link (macho.go changed) and clear precompiled pkg cache;
# building via make.bash takes ~25s and guarantees 100% consistent stdlib + tools.
(
  cd "$TARGET_DIR/src"
  GOROOT_BOOTSTRAP="$SRC_GOROOT" GOROOT_FINAL="$TARGET_DIR" ./make.bash
)

touch "$MARKER_FILE"
echo "==> Verifying patched crypto/x509 on macOS host..."
"$TARGET_DIR/bin/go" test crypto/x509 -run TestSystemVerify
echo "==> Legacy Go toolchain ready at $TARGET_DIR/bin/go"

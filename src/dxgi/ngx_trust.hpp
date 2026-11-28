// dxgi.dll part of DLSS -> MetalFX (SPDX-License-Identifier: LGPL-2.1-or-later): lets games load our
// NGX core (src/ngx_metalfx). Included once, by dxgi.cpp, which defines ngx_log().
#pragma once
#include <windows.h>
#include <psapi.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <cwctype>

void ngx_log(const char *text);

// ---- DLSS -> MetalFX: let games load our NGX core ----
// Games built with the DLSS SDK only load an NGX core (nvngx.dll / _nvngx.dll) that WinVerifyTrust
// accepts, i.e. one signed by NVIDIA. Ours (src/ngx_metalfx) is not. ngx_trust_patch() replaces the
// WinVerifyTrust import of every loaded module with a filter that accepts exactly our NGX core (a file
// named nvngx.dll or _nvngx.dll that carries our marker string) and passes every other check through.
namespace {
typedef LONG(WINAPI *PFN_WinVerifyTrust)(HWND, GUID *, LPVOID);
PFN_WinVerifyTrust g_real_wvt;

struct WtFileInfo { DWORD cbStruct; LPCWSTR pcwszFilePath; HANDLE hFile; const GUID *pgKnownSubject; };
struct WtData {
  DWORD cbStruct; LPVOID pPolicyCallbackData, pSIPClientData; DWORD dwUIChoice, fdwRevocationChecks, dwUnionChoice;
  WtFileInfo *pFile; DWORD dwStateAction; HANDLE hWVTStateData;
};
const GUID kGenericVerifyV2 = {0xaac56b, 0xcd44, 0x11d0, {0x8c, 0xc2, 0x0, 0xc0, 0x4f, 0xc2, 0x95, 0xee}};

bool is_our_ngx_core(const wchar_t *path) {
  if (!path) return false;
  const wchar_t *name = path;
  for (const wchar_t *c = path; *c; c++) if (*c == L'\\' || *c == L'/') name = c + 1;
  if (_wcsicmp(name, L"nvngx.dll") && _wcsicmp(name, L"_nvngx.dll")) return false;
  HANDLE f = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, 0, nullptr);
  if (f == INVALID_HANDLE_VALUE) return false;
  static const char marker[] = "ngx-metalfx: ";
  const DWORD m = sizeof(marker) - 1;
  char buf[(1 << 16) + 64];
  bool found = false;
  DWORD keep = 0, got = 0;
  // Whole file, in 64 KB blocks; the last m-1 bytes of a block are kept for a marker across blocks.
  while (!found && ReadFile(f, buf + keep, 1 << 16, &got, nullptr) && got) {
    DWORD n = keep + got;
    for (DWORD i = 0; !found && i + m <= n; i++) found = !memcmp(buf + i, marker, m);
    keep = n >= m - 1 ? m - 1 : n;
    memmove(buf, buf + n - keep, keep);
  }
  CloseHandle(f);
  return found;
}

const wchar_t *signed_file() {
  static wchar_t path[MAX_PATH];
  if (!path[0]) GetEnvironmentVariableW(L"D3D12MTL_NGX_SIGNED_FILE", path, MAX_PATH);
  return path[0] ? path : nullptr;
}

// WinVerifyTrust on our core checks the NVIDIA-signed file instead (so the state data the loader reads
// afterwards is real), and succeeds even where Wine cannot verify that signature.
LONG WINAPI filtered_wvt(HWND hwnd, GUID *action, LPVOID data) {
  auto *d = static_cast<WtData *>(data);
  if (action && d && !memcmp(action, &kGenericVerifyV2, sizeof(GUID)) && d->dwUnionChoice == 1 /* WTD_CHOICE_FILE */ &&
      d->pFile && is_our_ngx_core(d->pFile->pcwszFilePath)) {
    LONG r = 0;
    if (const wchar_t *sf = signed_file(); sf && g_real_wvt) {
      WtFileInfo file = *d->pFile;
      file.pcwszFilePath = sf;
      file.hFile = nullptr;
      WtFileInfo *orig = d->pFile;
      d->pFile = &file;
      r = g_real_wvt(hwnd, action, data);
      d->pFile = orig;
    }
    static LONG logged;
    if (!InterlockedExchange(&logged, 1)) {
      char line[160];
      snprintf(line, sizeof(line), "d3d12mtl: DLSS: accepting our NGX core (MetalFX) at the signature check (Wine's own verdict %#lx)",
               (unsigned long)r);
      ngx_log(line);
    }
    return 0;
  }
  return g_real_wvt ? g_real_wvt(hwnd, action, data) : (LONG)0x800B0100; // TRUST_E_NOSIGNATURE
}

// The loader also reads the signer from the file itself (CryptQueryObject, then the certificate's
// name and chain). For our core that query is answered from a genuine NVIDIA-signed file the game
// ships, named by D3D12MTL_NGX_SIGNED_FILE (the Steam tool sets it to the game's nvngx_dlss.dll).
typedef BOOL(WINAPI *PFN_CryptQueryObject)(DWORD, const void *, DWORD, DWORD, DWORD, DWORD *, DWORD *, DWORD *, void **,
                                          void **, const void **);
PFN_CryptQueryObject g_real_cqo;

BOOL WINAPI filtered_cqo(DWORD type, const void *object, DWORD content, DWORD format, DWORD flags, DWORD *encoding,
                         DWORD *content_type, DWORD *format_type, void **store, void **msg, const void **context) {
  const wchar_t *sf = nullptr;
  if (type == 1 /* CERT_QUERY_OBJECT_FILE */ && is_our_ngx_core((const wchar_t *)object) && (sf = signed_file())) {
    static LONG logged;
    if (!InterlockedExchange(&logged, 1)) ngx_log("d3d12mtl: DLSS: our NGX core's signer is read from the game's NVIDIA-signed DLSS file");
    object = sf;
  }
  return g_real_cqo ? g_real_cqo(type, object, content, format, flags, encoding, content_type, format_type, store, msg, context)
                    : FALSE;
}

typedef FARPROC(WINAPI *PFN_GetProcAddress)(HMODULE, LPCSTR);
PFN_GetProcAddress g_real_gpa;

// The NGX loader finds WinVerifyTrust with GetProcAddress, so that is the import filtered.
FARPROC WINAPI filtered_gpa(HMODULE m, LPCSTR name) {
  FARPROC f = g_real_gpa ? g_real_gpa(m, name) : nullptr;
  if (f && (uintptr_t)name > 0xffff && !strcmp(name, "WinVerifyTrust")) {
    if (!g_real_wvt) g_real_wvt = (PFN_WinVerifyTrust)(void *)f;
    return (FARPROC)(void *)filtered_wvt;
  }
  if (f && (uintptr_t)name > 0xffff && !strcmp(name, "CryptQueryObject")) {
    if (!g_real_cqo) g_real_cqo = (PFN_CryptQueryObject)(void *)f;
    return (FARPROC)(void *)filtered_cqo;
  }
  return f;
}

// Replaces imports dll!func of module m with repl; returns how many were replaced.
int patch_import(HMODULE m, const char *dll, const char *func, void *repl, void **real) {
  auto *base = (uint8_t *)m;
  auto *dos = (IMAGE_DOS_HEADER *)base;
  if (dos->e_magic != IMAGE_DOS_SIGNATURE) return 0;
  auto *nt = (IMAGE_NT_HEADERS *)(base + dos->e_lfanew);
  if (nt->Signature != IMAGE_NT_SIGNATURE || nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return 0;
  auto &dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
  if (!dir.VirtualAddress) return 0;
  int patched = 0;
  for (auto *imp = (IMAGE_IMPORT_DESCRIPTOR *)(base + dir.VirtualAddress); imp->Name; imp++) {
    if (_stricmp((const char *)(base + imp->Name), dll)) continue;
    auto *names = (IMAGE_THUNK_DATA64 *)(base + (imp->OriginalFirstThunk ? imp->OriginalFirstThunk : imp->FirstThunk));
    auto *iat = (IMAGE_THUNK_DATA64 *)(base + imp->FirstThunk);
    for (; names->u1.AddressOfData; names++, iat++) {
      if (IMAGE_SNAP_BY_ORDINAL64(names->u1.Ordinal)) continue;
      auto *ibn = (IMAGE_IMPORT_BY_NAME *)(base + names->u1.AddressOfData);
      if (strcmp((const char *)ibn->Name, func)) continue;
      if (iat->u1.Function == (ULONGLONG)(uintptr_t)repl) continue;
      if (!*real) *real = (void *)(uintptr_t)iat->u1.Function;
      DWORD old;
      if (VirtualProtect(&iat->u1.Function, sizeof(ULONGLONG), PAGE_READWRITE, &old)) {
        iat->u1.Function = (ULONGLONG)(uintptr_t)repl;
        VirtualProtect(&iat->u1.Function, sizeof(ULONGLONG), old, &old);
        patched++;
      }
    }
  }
  return patched;
}

int patch_module(HMODULE m) {
  // Only the game's own modules: Wine's DLLs and ours keep the real functions.
  wchar_t path[MAX_PATH];
  if (!GetModuleFileNameW(m, path, MAX_PATH)) return 0;
  for (wchar_t *c = path; *c; c++) *c = towlower(*c);
  if (wcsstr(path, L"\\windows\\")) return 0;
  return patch_import(m, "wintrust.dll", "WinVerifyTrust", (void *)filtered_wvt, (void **)&g_real_wvt) +
         patch_import(m, "crypt32.dll", "CryptQueryObject", (void *)filtered_cqo, (void **)&g_real_cqo) +
         patch_import(m, "kernel32.dll", "GetProcAddress", (void *)filtered_gpa, (void **)&g_real_gpa);
}
} // namespace

// all_modules=false: only the main executable (safe inside DllMain, before the game runs).
inline void ngx_trust_patch(bool all_modules) {
  char v[4];
  if (GetEnvironmentVariableA("D3D12MTL_DLSS", v, sizeof(v)) && v[0] == '0') return;
  static int n;
  if (!all_modules) { n += patch_module(GetModuleHandleW(nullptr)); return; }
  HMODULE mods[1024];
  DWORD need = 0;
  if (!K32EnumProcessModules(GetCurrentProcess(), mods, sizeof(mods), &need)) return;
  for (DWORD i = 0; i < need / sizeof(HMODULE) && i < 1024; i++) n += patch_module(mods[i]);
  static int logged;
  if (n && !logged++) {
    char line[160];
    snprintf(line, sizeof(line), "d3d12mtl: DLSS: filtering signature checks in %d import(s) so our NGX core can load", n);
    ngx_log(line);
  }
}


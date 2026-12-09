// d3d12core.dll for Tessera (Agility SDK 619, GAP-A-02 / MUL-01).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// IMPORTANT (MUL-01): Every export MUST be a real executable C thunk, NEVER a PE .def forwarder
// string (e.g. "D3D12GetInterface=d3d12.D3D12GetInterface"). Games such as God of War Ragnarok
// parse the PE Export Address Table directly and jump to the RVA; a PE forwarder string would
// jump into ASCII bytes and crash immediately.
#include <windows.h>
#include <d3d12.h>

static HMODULE load_d3d12() {
  static HMODULE mod = nullptr;
  if (!mod) {
    mod = GetModuleHandleW(L"d3d12.dll");
    if (!mod) mod = LoadLibraryW(L"d3d12.dll");
  }
  return mod;
}

template <typename Fn> static Fn resolve(const char *name) {
  HMODULE m = load_d3d12();
  return m ? reinterpret_cast<Fn>(reinterpret_cast<void *>(GetProcAddress(m, name))) : nullptr;
}

extern "C" {

// Exported Agility SDK version symbol (619).
__declspec(dllexport) extern const UINT D3D12SDKVersion = 619;

HRESULT WINAPI D3D12GetInterface(REFCLSID rclsid, REFIID riid, void **ppvDebug) {
  auto fn = resolve<HRESULT(WINAPI *)(REFCLSID, REFIID, void **)>("D3D12GetInterface");
  if (!fn) { if (ppvDebug) *ppvDebug = nullptr; return E_NOINTERFACE; }
  return fn(rclsid, riid, ppvDebug);
}

HRESULT WINAPI D3D12CreateDevice(IUnknown *pAdapter, D3D_FEATURE_LEVEL MinimumFeatureLevel, REFIID riid, void **ppDevice) {
  auto fn = resolve<HRESULT(WINAPI *)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **)>("D3D12CreateDevice");
  if (!fn) { if (ppDevice) *ppDevice = nullptr; return E_FAIL; }
  return fn(pAdapter, MinimumFeatureLevel, riid, ppDevice);
}

HRESULT WINAPI D3D12GetDebugInterface(REFIID riid, void **ppvDebug) {
  auto fn = resolve<HRESULT(WINAPI *)(REFIID, void **)>("D3D12GetDebugInterface");
  if (!fn) { if (ppvDebug) *ppvDebug = nullptr; return E_NOINTERFACE; }
  return fn(riid, ppvDebug);
}

HRESULT WINAPI D3D12EnableExperimentalFeatures(UINT NumFeatures, const IID *pIIDs, void *pConfigurationStructs,
                                               UINT *pConfigurationStructSizes) {
  auto fn = resolve<HRESULT(WINAPI *)(UINT, const IID *, void *, UINT *)>("D3D12EnableExperimentalFeatures");
  return fn ? fn(NumFeatures, pIIDs, pConfigurationStructs, pConfigurationStructSizes) : E_NOINTERFACE;
}

HRESULT WINAPI D3D12CreateRootSignatureDeserializer(LPCVOID pSrcData, SIZE_T SrcDataSizeInBytes, REFIID pRootSignatureDeserializerInterface,
                                                    void **ppRootSignatureDeserializer) {
  auto fn = resolve<HRESULT(WINAPI *)(LPCVOID, SIZE_T, REFIID, void **)>("D3D12CreateRootSignatureDeserializer");
  if (!fn) { if (ppRootSignatureDeserializer) *ppRootSignatureDeserializer = nullptr; return E_NOTIMPL; }
  return fn(pSrcData, SrcDataSizeInBytes, pRootSignatureDeserializerInterface, ppRootSignatureDeserializer);
}

HRESULT WINAPI D3D12CreateVersionedRootSignatureDeserializer(LPCVOID pSrcData, SIZE_T SrcDataSizeInBytes,
                                                             REFIID pRootSignatureDeserializerInterface,
                                                             void **ppRootSignatureDeserializer) {
  auto fn = resolve<HRESULT(WINAPI *)(LPCVOID, SIZE_T, REFIID, void **)>("D3D12CreateVersionedRootSignatureDeserializer");
  if (!fn) { if (ppRootSignatureDeserializer) *ppRootSignatureDeserializer = nullptr; return E_NOTIMPL; }
  return fn(pSrcData, SrcDataSizeInBytes, pRootSignatureDeserializerInterface, ppRootSignatureDeserializer);
}

HRESULT WINAPI D3D12SerializeRootSignature(const D3D12_ROOT_SIGNATURE_DESC *pRootSignature, D3D_ROOT_SIGNATURE_VERSION Version,
                                           ID3DBlob **ppBlob, ID3DBlob **ppErrorBlob) {
  auto fn = resolve<HRESULT(WINAPI *)(const D3D12_ROOT_SIGNATURE_DESC *, D3D_ROOT_SIGNATURE_VERSION, ID3DBlob **, ID3DBlob **)>("D3D12SerializeRootSignature");
  if (!fn) { if (ppBlob) *ppBlob = nullptr; return E_NOTIMPL; }
  return fn(pRootSignature, Version, ppBlob, ppErrorBlob);
}

HRESULT WINAPI D3D12SerializeVersionedRootSignature(const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *pRootSignature,
                                                    ID3DBlob **ppBlob, ID3DBlob **ppErrorBlob) {
  auto fn = resolve<HRESULT(WINAPI *)(const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *, ID3DBlob **, ID3DBlob **)>("D3D12SerializeVersionedRootSignature");
  if (!fn) { if (ppBlob) *ppBlob = nullptr; return E_NOTIMPL; }
  return fn(pRootSignature, ppBlob, ppErrorBlob);
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) DisableThreadLibraryCalls(instance);
  return TRUE;
}

} // extern "C"

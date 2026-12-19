#pragma once

#include "windows.h"

#define COINIT_MULTITHREADED 0x0
#define CLSCTX_ALL 0x17

inline HRESULT CoInitializeEx(void*, DWORD) { return S_OK; }
inline void CoUninitialize() {}
inline void CoTaskMemFree(void*) {}
inline HRESULT CoCreateInstance(REFCLSID, IUnknown*, DWORD, REFIID, void**) { return E_FAIL; }

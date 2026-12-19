#pragma once

#include "windows.h"

typedef struct _PROPERTYKEY {
    GUID fmtid;
    DWORD pid;
} PROPERTYKEY;

#define VT_LPWSTR 31

typedef struct tagPROPVARIANT {
    WORD vt;
    LPWSTR pwszVal;
} PROPVARIANT;

inline void PropVariantInit(PROPVARIANT* pvar) {
    if (pvar) *pvar = {};
}
inline HRESULT PropVariantClear(PROPVARIANT*) { return S_OK; }

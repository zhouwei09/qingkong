#pragma once

#include <cstdint>
#include <cstddef>
#include <type_traits>

#ifndef WINAPI
#define WINAPI
#endif
#ifndef CALLBACK
#define CALLBACK
#endif
#ifndef STDMETHODCALLTYPE
#define STDMETHODCALLTYPE
#endif
#ifndef __declspec
#define __declspec(x)
#endif

typedef struct _GUID {
    uint32_t Data1;
    uint16_t Data2;
    uint16_t Data3;
    uint8_t Data4[8];
} GUID;
typedef GUID IID;
typedef GUID CLSID;
#define REFIID const IID&
#define REFCLSID const CLSID&

#ifndef __uuidof
template <typename T>
struct _QkStubGuidOf {
    static constexpr GUID value = {0, 0, 0, {0, 0, 0, 0, 0, 0, 0, 0}};
};
#define __uuidof(T) (_QkStubGuidOf<T>::value)
#endif
#ifndef IID_PPV_ARGS
#define IID_PPV_ARGS(ppType) \
    (_QkStubGuidOf<std::remove_cvref_t<decltype(**(ppType))>>::value), reinterpret_cast<void**>(ppType)
#endif

typedef int BOOL;
typedef unsigned char BYTE;
typedef unsigned short WORD;
typedef unsigned int UINT;
typedef unsigned int UINT32;
typedef int INT;
typedef long LONG;
typedef unsigned long DWORD;
typedef int64_t INT64;
typedef uint64_t UINT64;
typedef LONG HRESULT;
typedef const wchar_t* PCWSTR;
typedef const wchar_t* LPCWSTR;
typedef wchar_t* LPWSTR;
typedef void* HANDLE;
typedef void* HWND;
typedef void* HMODULE;
typedef void* HINSTANCE;
typedef uintptr_t WPARAM;
typedef intptr_t LPARAM;
typedef intptr_t LRESULT;

#ifndef TRUE
#define TRUE 1
#endif
#ifndef FALSE
#define FALSE 0
#endif
#ifndef MAX_PATH
#define MAX_PATH 260
#endif
#ifndef S_OK
#define S_OK ((HRESULT)0L)
#endif
#ifndef E_FAIL
#define E_FAIL ((HRESULT)0x80004005L)
#endif
#ifndef ERROR_SUCCESS
#define ERROR_SUCCESS 0L
#endif
#ifndef SUCCEEDED
#define SUCCEEDED(hr) (((HRESULT)(hr)) >= 0)
#endif
#ifndef FAILED
#define FAILED(hr) (((HRESULT)(hr)) < 0)
#endif

inline bool operator==(const GUID& a, const GUID& b) {
    return a.Data1 == b.Data1 && a.Data2 == b.Data2 && a.Data3 == b.Data3;
}

typedef union _LARGE_INTEGER {
    int64_t QuadPart;
} LARGE_INTEGER;

typedef struct tagPOINT {
    LONG x;
    LONG y;
} POINT;

typedef struct tagRECT {
    LONG left;
    LONG top;
    LONG right;
    LONG bottom;
} RECT;

typedef struct _POINTL {
    LONG x;
    LONG y;
} POINTL;

typedef struct _LUID {
    DWORD LowPart;
    LONG HighPart;
} LUID;

typedef struct tagMSG {
    HWND hwnd;
    UINT message;
    WPARAM wParam;
    LPARAM lParam;
} MSG;

typedef LRESULT(CALLBACK* WNDPROC)(HWND, UINT, WPARAM, LPARAM);

typedef struct tagWNDCLASSEXW {
    UINT cbSize;
    UINT style;
    WNDPROC lpfnWndProc;
    int cbClsExtra;
    int cbWndExtra;
    HINSTANCE hInstance;
    void* hIcon;
    void* hCursor;
    void* hbrBackground;
    LPCWSTR lpszMenuName;
    LPCWSTR lpszClassName;
    void* hIconSm;
} WNDCLASSEXW;

struct IUnknown {
    virtual HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppvObject) = 0;
    virtual DWORD STDMETHODCALLTYPE AddRef() = 0;
    virtual DWORD STDMETHODCALLTYPE Release() = 0;
    virtual ~IUnknown() = default;
};

#define CP_UTF8 65001
#define CTRL_C_EVENT 0
#define CTRL_BREAK_EVENT 1
#define CTRL_CLOSE_EVENT 2
#define CTRL_SHUTDOWN_EVENT 6
#define WM_CLOSE 0x0010
#define WM_DESTROY 0x0002
#define WM_QUIT 0x0012
#define WS_OVERLAPPEDWINDOW 0x00CF0000L
#define CW_USEDEFAULT ((int)0x80000000)
#define SW_SHOW 5
#define PM_REMOVE 0x0001
#define SM_CXSCREEN 0
#define SM_CYSCREEN 1
#define SM_XVIRTUALSCREEN 76
#define SM_YVIRTUALSCREEN 77
#define SM_CXVIRTUALSCREEN 78
#define SM_CYVIRTUALSCREEN 79

#define DM_POSITION 0x00000020L
#define DM_PELSWIDTH 0x00080000L
#define DM_PELSHEIGHT 0x00100000L
#define DM_DISPLAYFREQUENCY 0x00400000L
#define ENUM_CURRENT_SETTINGS ((DWORD)-1)
#define CDS_UPDATEREGISTRY 0x00000001
#define CDS_SET_PRIMARY 0x00000010
#define DISP_CHANGE_SUCCESSFUL 0

typedef struct _DISPLAY_DEVICEW {
    DWORD cb;
    wchar_t DeviceName[32];
    wchar_t DeviceString[128];
    DWORD StateFlags;
    wchar_t DeviceID[128];
    wchar_t DeviceKey[128];
} DISPLAY_DEVICEW;

typedef struct _devicemodeW {
    wchar_t dmDeviceName[32];
    WORD dmSize;
    DWORD dmFields;
    POINTL dmPosition;
    DWORD dmPelsWidth;
    DWORD dmPelsHeight;
    DWORD dmDisplayFrequency;
} DEVMODEW;

typedef struct DISPLAYCONFIG_PATH_INFO {
    uint64_t reserved[9];
} DISPLAYCONFIG_PATH_INFO;

typedef struct DISPLAYCONFIG_MODE_INFO {
    uint64_t reserved[8];
} DISPLAYCONFIG_MODE_INFO;

#define QDC_ONLY_ACTIVE_PATHS 0x00000002
#define SDC_TOPOLOGY_CLONE 0x00000002
#define SDC_USE_SUPPLIED_DISPLAY_CONFIG 0x00000020
#define SDC_APPLY 0x00000080
#define SDC_ALLOW_CHANGES 0x00000400

// SendInput & Touch injection stubs
#define INPUT_MOUSE 0
#define INPUT_KEYBOARD 1
#define MOUSEEVENTF_MOVE 0x0001
#define MOUSEEVENTF_LEFTDOWN 0x0002
#define MOUSEEVENTF_LEFTUP 0x0004
#define MOUSEEVENTF_RIGHTDOWN 0x0008
#define MOUSEEVENTF_RIGHTUP 0x0010
#define MOUSEEVENTF_MIDDLEDOWN 0x0020
#define MOUSEEVENTF_MIDDLEUP 0x0040
#define MOUSEEVENTF_WHEEL 0x0800
#define MOUSEEVENTF_HWHEEL 0x01000
#define MOUSEEVENTF_VIRTUALDESK 0x4000
#define MOUSEEVENTF_ABSOLUTE 0x8000
#define KEYEVENTF_EXTENDEDKEY 0x0001
#define KEYEVENTF_KEYUP 0x0002
#define KEYEVENTF_UNICODE 0x0004
#define KEYEVENTF_SCANCODE 0x0008

typedef struct tagMOUSEINPUT {
    LONG dx;
    LONG dy;
    DWORD mouseData;
    DWORD dwFlags;
    DWORD time;
    uintptr_t dwExtraInfo;
} MOUSEINPUT;

typedef struct tagKEYBDINPUT {
    WORD wVk;
    WORD wScan;
    DWORD dwFlags;
    DWORD time;
    uintptr_t dwExtraInfo;
} KEYBDINPUT;

typedef struct tagINPUT {
    DWORD type;
    union {
        MOUSEINPUT mi;
        KEYBDINPUT ki;
    };
} INPUT;

#define TOUCH_FEEDBACK_DEFAULT 0x1
#define TOUCH_FLAG_NONE 0x00000000
#define TOUCH_MASK_CONTACTAREA 0x00000001
#define TOUCH_MASK_ORIENTATION 0x00000002
#define TOUCH_MASK_PRESSURE 0x00000004
#define PT_TOUCH 2
#define POINTER_FLAG_INRANGE 0x00000002
#define POINTER_FLAG_INCONTACT 0x00000004
#define POINTER_FLAG_DOWN 0x00010000
#define POINTER_FLAG_UPDATE 0x00020000
#define POINTER_FLAG_UP 0x00040000
#define POINTER_FLAG_CANCELED 0x00008000

typedef struct tagPOINTER_INFO {
    DWORD pointerType;
    UINT32 pointerId;
    UINT32 frameId;
    DWORD pointerFlags;
    HANDLE sourceDevice;
    HWND hwndTarget;
    POINT ptPixelLocation;
} POINTER_INFO;

typedef struct tagPOINTER_TOUCH_INFO {
    POINTER_INFO pointerInfo;
    DWORD touchFlags;
    DWORD touchMask;
    RECT rcContact;
    RECT rcContactRaw;
    UINT32 orientation;
    UINT32 pressure;
} POINTER_TOUCH_INFO;

typedef BOOL(WINAPI* PHANDLER_ROUTINE)(DWORD);

inline BOOL QueryPerformanceFrequency(LARGE_INTEGER* lpFrequency) {
    if (lpFrequency) lpFrequency->QuadPart = 10000000LL;
    return TRUE;
}
inline BOOL QueryPerformanceCounter(LARGE_INTEGER* lpPerformanceCount) {
    if (lpPerformanceCount) lpPerformanceCount->QuadPart = 0;
    return TRUE;
}
inline HMODULE LoadLibraryW(LPCWSTR) { return nullptr; }
inline BOOL FreeLibrary(HMODULE) { return TRUE; }
inline void* GetProcAddress(HMODULE, const char*) { return nullptr; }
inline DWORD WaitForSingleObjectEx(HANDLE, DWORD, BOOL) { return 0; }
inline BOOL CloseHandle(HANDLE) { return TRUE; }
inline void Sleep(DWORD) {}
inline DWORD GetEnvironmentVariableW(LPCWSTR, LPWSTR, DWORD) { return 0; }
inline BOOL CreateDirectoryW(LPCWSTR, void*) { return TRUE; }
inline BOOL DeleteFileW(LPCWSTR) { return TRUE; }
inline int WideCharToMultiByte(UINT, DWORD, LPCWSTR, int, char*, int, const char*, BOOL*) { return 0; }
inline int MultiByteToWideChar(UINT, DWORD, const char*, int, LPWSTR, int) { return 0; }
inline BOOL EnumDisplayDevicesW(LPCWSTR, DWORD, DISPLAY_DEVICEW*, DWORD) { return FALSE; }
inline BOOL EnumDisplaySettingsW(LPCWSTR, DWORD, DEVMODEW*) { return FALSE; }
inline LONG ChangeDisplaySettingsExW(LPCWSTR, DEVMODEW*, HWND, DWORD, void*) { return 0; }
inline LONG GetDisplayConfigBufferSizes(UINT32, UINT32*, UINT32*) { return ERROR_SUCCESS; }
inline LONG QueryDisplayConfig(UINT32, UINT32*, DISPLAYCONFIG_PATH_INFO*, UINT32*, DISPLAYCONFIG_MODE_INFO*, void*) { return ERROR_SUCCESS; }
inline LONG SetDisplayConfig(UINT32, DISPLAYCONFIG_PATH_INFO*, UINT32, DISPLAYCONFIG_MODE_INFO*, UINT32) { return ERROR_SUCCESS; }
inline int GetSystemMetrics(int) { return 1920; }
inline UINT SendInput(UINT cInputs, INPUT*, int) { return cInputs; }
inline BOOL InitializeTouchInjection(UINT32, DWORD) { return TRUE; }
inline BOOL InjectTouchInput(UINT32, const POINTER_TOUCH_INFO*) { return TRUE; }
inline BOOL SetConsoleCtrlHandler(PHANDLER_ROUTINE, BOOL) { return TRUE; }
inline HMODULE GetModuleHandleW(LPCWSTR) { return nullptr; }
inline WORD RegisterClassExW(const WNDCLASSEXW*) { return 1; }
inline HWND CreateWindowExW(DWORD, LPCWSTR, LPCWSTR, DWORD, int, int, int, int, HWND, void*, HINSTANCE, void*) { return nullptr; }
inline BOOL DestroyWindow(HWND) { return TRUE; }
inline BOOL ShowWindow(HWND, int) { return TRUE; }
inline BOOL PeekMessageW(MSG*, HWND, UINT, UINT, UINT) { return FALSE; }
inline BOOL TranslateMessage(const MSG*) { return TRUE; }
inline LRESULT DispatchMessageW(const MSG*) { return 0; }
inline LRESULT DefWindowProcW(HWND, UINT, WPARAM, LPARAM) { return 0; }
inline void PostQuitMessage(int) {}

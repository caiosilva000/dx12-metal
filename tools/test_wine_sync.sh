#!/bin/bash
# Fast regression suite for Tessera's Wine 11.0 sync & CPU/RPC optimizations:
#   - 0019: DXMsync v3.3 (direct-futex, alertable single-object APC, WFMO(ANY) fwd_objs,
#           atomic WaitAll, exact PulseEvent, SignalObjectAndWait, SIGKILL + WAIT_ABANDONED)
#   - 0020: set_thread_info TLS + real-handle + ThreadName cache, fsync_info precache,
#           NtYieldExecution spin-burst coalescing
# Also runs core sync tests under Protium fsync fallback (WINEDXMSYNC=0).
#
# Usage: tools/test_wine_sync.sh [--runtime <dir>] [--toolchain <dir>]
set -euo pipefail

RUNTIME=${RUNTIME:-$HOME/projects/protium-release/runtime-d3d12mtl}
TOOLCHAIN=${TOOLCHAIN:-$HOME/projects/proton-macos-toolchain/llvm-mingw-20261020-ucrt-macos-universal}
while [ $# -gt 0 ]; do
    case $1 in
        --runtime) RUNTIME=$2; shift ;;
        --toolchain) TOOLCHAIN=$2; shift ;;
        *) echo "usage: $0 [--runtime <dir>] [--toolchain <dir>]" >&2; exit 2 ;;
    esac
    shift
done

WINE="$RUNTIME/bin/wine"
WINESERVER="$RUNTIME/bin/wineserver"
CC="$TOOLCHAIN/bin/x86_64-w64-mingw32-gcc"
[ -x "$CC" ] || CC="$TOOLCHAIN/bin/aarch64-w64-mingw32-gcc"
[ -x "$WINE" ] || { echo "error: wine not found at $WINE" >&2; exit 1; }
[ -x "$CC" ] || { echo "error: mingw gcc not found under $TOOLCHAIN" >&2; exit 1; }

TMP=$(mktemp -d /tmp/dxm_regress.XXXXXX)
cleanup() {
    WINEPREFIX="$TMP/pfx_dxm" "$WINESERVER" -k 2>/dev/null || true
    WINEPREFIX="$TMP/pfx_fsync" "$WINESERVER" -k 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

cat > "$TMP/sync_regress.c" <<'EOF'
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("  FAIL: %s (line %d, err=%lu)\n", msg, __LINE__, GetLastError()); failures++; return; } \
} while (0)

static volatile LONG g_apc_ran = 0;
static VOID CALLBACK test_apc(ULONG_PTR param) { InterlockedAdd(&g_apc_ran, (LONG)param); }

struct apc_arg { HANDLE hThread; HANDLE hEv; DWORD delay_ms; };
static DWORD WINAPI apc_sender(LPVOID p) {
    struct apc_arg *a = (struct apc_arg *)p;
    if (a->delay_ms) Sleep(a->delay_ms);
    if (a->hThread) QueueUserAPC(test_apc, a->hThread, 7);
    if (a->hEv) SetEvent(a->hEv);
    return 0;
}

static void test_events_and_sem(void) {
    HANDLE ev = CreateEventA(NULL, FALSE, FALSE, NULL);
    CHECK(ev != NULL, "CreateEvent auto");
    CHECK(WaitForSingleObject(ev, 0) == WAIT_TIMEOUT, "auto unsignaled poll");
    SetEvent(ev);
    CHECK(WaitForSingleObject(ev, 0) == WAIT_OBJECT_0, "auto signaled acquire");
    CHECK(WaitForSingleObject(ev, 0) == WAIT_TIMEOUT, "auto consumed");
    CloseHandle(ev);

    HANDLE mev = CreateEventA(NULL, TRUE, TRUE, NULL);
    CHECK(WaitForSingleObject(mev, 0) == WAIT_OBJECT_0, "manual stays signaled 1");
    CHECK(WaitForSingleObject(mev, 0) == WAIT_OBJECT_0, "manual stays signaled 2");
    ResetEvent(mev);
    CHECK(WaitForSingleObject(mev, 0) == WAIT_TIMEOUT, "manual reset");
    CloseHandle(mev);

    HANDLE sem = CreateSemaphoreA(NULL, 2, 3, NULL);
    CHECK(WaitForSingleObject(sem, 0) == WAIT_OBJECT_0, "sem 1");
    CHECK(WaitForSingleObject(sem, 0) == WAIT_OBJECT_0, "sem 2");
    CHECK(WaitForSingleObject(sem, 0) == WAIT_TIMEOUT, "sem empty");
    LONG prev = -1;
    CHECK(ReleaseSemaphore(sem, 1, &prev) && prev == 0, "sem release");
    CHECK(!ReleaseSemaphore(sem, 5, &prev), "sem max limit enforced");
    CHECK(WaitForSingleObject(sem, 0) == WAIT_OBJECT_0, "sem re-acquire");
    CloseHandle(sem);
    printf("  PASS: events_and_sem\n");
}

struct mtx_arg { HANDLE mtx; volatile LONG *counter; int iters; };
static DWORD WINAPI mtx_worker(LPVOID p) {
    struct mtx_arg *a = (struct mtx_arg *)p;
    for (int i = 0; i < a->iters; i++) {
        DWORD r = WaitForSingleObject(a->mtx, 5000);
        if (r != WAIT_OBJECT_0) return 1;
        /* recursive lock */
        r = WaitForSingleObject(a->mtx, 5000);
        if (r != WAIT_OBJECT_0) return 2;
        (*a->counter)++;
        ReleaseMutex(a->mtx);
        ReleaseMutex(a->mtx);
    }
    return 0;
}

static void test_mutex_contention(void) {
    HANDLE mtx = CreateMutexA(NULL, FALSE, NULL);
    volatile LONG counter = 0;
    HANDLE th[4];
    struct mtx_arg a = { mtx, &counter, 1500 };
    for (int i = 0; i < 4; i++) th[i] = CreateThread(NULL, 0, mtx_worker, &a, 0, NULL);
    DWORD w = WaitForMultipleObjects(4, th, TRUE, 10000);
    CHECK(w == WAIT_OBJECT_0, "mutex workers joined");
    for (int i = 0; i < 4; i++) { DWORD ec = 99; GetExitCodeThread(th[i], &ec); CHECK(ec == 0, "mutex worker exit 0"); CloseHandle(th[i]); }
    CHECK(counter == 6000, "mutex mutual exclusion exact count");
    CloseHandle(mtx);
    printf("  PASS: mutex_contention\n");
}

static void test_alertable_single_direct_futex(void) {
    HANDLE ev = CreateEventA(NULL, FALSE, FALSE, NULL);
    HANDLE hSelf = NULL;
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &hSelf, 0, FALSE, DUPLICATE_SAME_ACCESS);
    CHECK(hSelf != NULL, "dup self thread handle");

    /* 1. Already queued APC before alertable wait */
    g_apc_ran = 0;
    CHECK(QueueUserAPC(test_apc, hSelf, 3) != 0, "queue immediate APC");
    DWORD r = WaitForSingleObjectEx(ev, 2000, TRUE);
    CHECK(r == WAIT_IO_COMPLETION && g_apc_ran == 3, "alertable wait delivers pre-queued APC");

    /* 2. Sleeping in alertable single-object direct-futex, woken by QueueUserAPC from another thread */
    g_apc_ran = 0;
    struct apc_arg a = { hSelf, NULL, 30 };
    HANDLE t = CreateThread(NULL, 0, apc_sender, &a, 0, NULL);
    r = WaitForSingleObjectEx(ev, 3000, TRUE);
    CHECK(r == WAIT_IO_COMPLETION && g_apc_ran == 7, "alertable direct-futex woken by remote QueueUserAPC");
    WaitForSingleObject(t, 2000);
    CloseHandle(t);

    /* 3. Alertable wait woken by event signal (no APC) */
    g_apc_ran = 0;
    struct apc_arg a2 = { NULL, ev, 20 };
    t = CreateThread(NULL, 0, apc_sender, &a2, 0, NULL);
    r = WaitForSingleObjectEx(ev, 3000, TRUE);
    CHECK(r == WAIT_OBJECT_0 && g_apc_ran == 0, "alertable direct-futex woken by event");
    WaitForSingleObject(t, 2000);
    CloseHandle(t);

    /* 4. Alertable timeout with no APC or event */
    r = WaitForSingleObjectEx(ev, 25, TRUE);
    CHECK(r == WAIT_TIMEOUT, "alertable direct-futex timeout");

    CloseHandle(hSelf);
    CloseHandle(ev);
    printf("  PASS: alertable_single_direct_futex\n");
}

struct sig_arg { HANDLE h; DWORD delay_ms; };
static DWORD WINAPI delayed_set(LPVOID p) {
    struct sig_arg *a = (struct sig_arg *)p;
    Sleep(a->delay_ms);
    SetEvent(a->h);
    return 0;
}

static void test_wfmo_any_and_all(void) {
    /* WFMO(ANY) 2..4 objects (fwd_objs path) and 6 objects (queue path) */
    HANDLE evs[6];
    for (int i = 0; i < 6; i++) evs[i] = CreateEventA(NULL, FALSE, FALSE, NULL);

    struct sig_arg a2 = { evs[1], 20 };
    HANDLE t = CreateThread(NULL, 0, delayed_set, &a2, 0, NULL);
    DWORD r = WaitForMultipleObjects(2, evs, FALSE, 3000);
    CHECK(r == WAIT_OBJECT_0 + 1, "WFMO(ANY, 2) secondary fwd wake");
    WaitForSingleObject(t, 2000); CloseHandle(t);

    struct sig_arg a4 = { evs[3], 20 };
    t = CreateThread(NULL, 0, delayed_set, &a4, 0, NULL);
    r = WaitForMultipleObjects(4, evs, FALSE, 3000);
    CHECK(r == WAIT_OBJECT_0 + 3, "WFMO(ANY, 4) secondary fwd wake");
    WaitForSingleObject(t, 2000); CloseHandle(t);

    struct sig_arg a6 = { evs[5], 20 };
    t = CreateThread(NULL, 0, delayed_set, &a6, 0, NULL);
    r = WaitForMultipleObjects(6, evs, FALSE, 3000);
    CHECK(r == WAIT_OBJECT_0 + 5, "WFMO(ANY, 6) queue wake");
    WaitForSingleObject(t, 2000); CloseHandle(t);

    /* Atomic WaitAll: partial signal must NOT consume auto-reset event */
    SetEvent(evs[0]);
    r = WaitForMultipleObjects(2, evs, TRUE, 20);
    CHECK(r == WAIT_TIMEOUT, "WaitAll partial timeout");
    CHECK(WaitForSingleObject(evs[0], 0) == WAIT_OBJECT_0, "WaitAll did not consume evs[0]");

    /* Atomic WaitAll complete wake */
    SetEvent(evs[0]);
    struct sig_arg aw = { evs[1], 20 };
    t = CreateThread(NULL, 0, delayed_set, &aw, 0, NULL);
    r = WaitForMultipleObjects(2, evs, TRUE, 3000);
    CHECK(r == WAIT_OBJECT_0, "WaitAll both signaled");
    CHECK(WaitForSingleObject(evs[0], 0) == WAIT_TIMEOUT && WaitForSingleObject(evs[1], 0) == WAIT_TIMEOUT, "WaitAll consumed both");
    WaitForSingleObject(t, 2000); CloseHandle(t);

    for (int i = 0; i < 6; i++) CloseHandle(evs[i]);
    printf("  PASS: wfmo_any_and_all\n");
}

struct pulse_arg { HANDLE ev; HANDLE ready; volatile LONG *woken; };
static DWORD WINAPI pulse_waiter(LPVOID p) {
    struct pulse_arg *a = (struct pulse_arg *)p;
    SetEvent(a->ready);
    if (WaitForSingleObject(a->ev, 3000) == WAIT_OBJECT_0) InterlockedIncrement(a->woken);
    return 0;
}

static void test_pulse_and_signal_wait(void) {
    HANDLE mev = CreateEventA(NULL, TRUE, FALSE, NULL);
    HANDLE ready[3], th[3];
    volatile LONG woken = 0;
    struct pulse_arg pa[3];
    for (int i = 0; i < 3; i++) {
        ready[i] = CreateEventA(NULL, FALSE, FALSE, NULL);
        pa[i].ev = mev; pa[i].ready = ready[i]; pa[i].woken = &woken;
        th[i] = CreateThread(NULL, 0, pulse_waiter, &pa[i], 0, NULL);
    }
    WaitForMultipleObjects(3, ready, TRUE, 3000);
    Sleep(25);
    PulseEvent(mev);
    CHECK(WaitForMultipleObjects(3, th, TRUE, 3000) == WAIT_OBJECT_0, "PulseEvent manual woke all 3");
    CHECK(woken == 3, "PulseEvent manual count == 3");
    CHECK(WaitForSingleObject(mev, 0) == WAIT_TIMEOUT, "PulseEvent manual did not stay signaled");
    for (int i = 0; i < 3; i++) { CloseHandle(ready[i]); CloseHandle(th[i]); }
    CloseHandle(mev);

    HANDLE s1 = CreateEventA(NULL, FALSE, FALSE, NULL);
    HANDLE s2 = CreateEventA(NULL, FALSE, TRUE, NULL);
    CHECK(SignalObjectAndWait(s1, s2, 1000, FALSE) == WAIT_OBJECT_0, "SignalObjectAndWait");
    CHECK(WaitForSingleObject(s1, 0) == WAIT_OBJECT_0, "SignalObjectAndWait signaled s1");
    CloseHandle(s1); CloseHandle(s2);
    printf("  PASS: pulse_and_signal_wait\n");
}

struct susp_arg { HANDLE evs[6]; volatile LONG *stop; int id; };
static DWORD WINAPI susp_worker(LPVOID p) {
    struct susp_arg *a = (struct susp_arg *)p;
    int k = a->id;
    while (!InterlockedCompareExchange(a->stop, 0, 0)) {
        WaitForMultipleObjectsEx(6, a->evs, FALSE, 1, TRUE);
        WaitForMultipleObjects(2, a->evs, TRUE, 0);
        SetEvent(a->evs[k % 6]);
        if ((k & 3) == 0) PulseEvent(a->evs[(k + 1) % 6]);
        else if ((k & 3) == 1) ResetEvent(a->evs[(k + 2) % 6]);
        k++;
    }
    return 0;
}

static void test_suspend_deadlock_stress(void) {
    /* Regression for 0021 (Elden Ring freeze): SIGUSR1 SuspendThread while a worker
     * holds a DXMsync shared-memory lock + concurrent QueueUserAPC/wineserver calls. */
    struct susp_arg a;
    volatile LONG stop = 0;
    HANDLE th[4];
    a.stop = &stop;
    for (int i = 0; i < 6; i++) a.evs[i] = CreateEventA(NULL, (i & 1) != 0, FALSE, NULL);
    struct susp_arg wa[4];
    for (int i = 0; i < 4; i++) {
        wa[i] = a;
        wa[i].id = i;
        th[i] = CreateThread(NULL, 0, susp_worker, &wa[i], 0, NULL);
        CHECK(th[i] != NULL, "create susp_worker");
    }
    for (int r = 0; r < 600; r++) {
        for (int i = 0; i < 4; i++) {
            QueueUserAPC(test_apc, th[i], 1);
            DWORD sc = SuspendThread(th[i]);
            CHECK(sc != (DWORD)-1, "SuspendThread");
            Sleep(0);
            /* Force a wineserver round-trip while worker is suspended */
            CHECK(GetThreadPriority(th[i]) != THREAD_PRIORITY_ERROR_RETURN, "wineserver alive while suspended");
            CHECK(ResumeThread(th[i]) != (DWORD)-1, "ResumeThread");
            SetEvent(a.evs[(r + i) % 6]);
        }
    }
    InterlockedExchange(&stop, 1);
    for (int i = 0; i < 6; i++) SetEvent(a.evs[i]);
    CHECK(WaitForMultipleObjects(4, th, TRUE, 10000) == WAIT_OBJECT_0, "suspend_deadlock_stress workers joined");
    for (int i = 0; i < 4; i++) CloseHandle(th[i]);
    for (int i = 0; i < 6; i++) CloseHandle(a.evs[i]);
    printf("  PASS: suspend_deadlock_stress (2400 suspend/resume + APC cycles)\n");
}

int main(void) {
    test_events_and_sem();
    test_mutex_contention();
    test_alertable_single_direct_futex();
    test_wfmo_any_and_all();
    test_pulse_and_signal_wait();
    test_suspend_deadlock_stress();
    printf("sync_regress: %s (%d failures)\n", failures ? "FAILED" : "ALL PASS", failures);
    return failures ? 1 : 0;
}
EOF

cat > "$TMP/sigkill_regress.c" <<'EOF'
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc >= 4 && strcmp(argv[1], "child") == 0) {
        HANDLE m = OpenMutexA(SYNCHRONIZE, FALSE, argv[2]);
        HANDLE r = OpenEventA(EVENT_MODIFY_STATE, FALSE, argv[3]);
        if (!m || !r) return 2;
        if (WaitForSingleObject(m, 5000) != WAIT_OBJECT_0) return 3;
        SetEvent(r);
        Sleep(60000); /* parent will TerminateProcess us while holding m */
        return 0;
    }

    char exe[MAX_PATH];
    GetModuleFileNameA(NULL, exe, MAX_PATH);
    int rounds = 10, pass = 0;
    for (int i = 0; i < rounds; i++) {
        char mname[64], rname[64], cmd[512];
        snprintf(mname, sizeof(mname), "Local\\DxmSigMtx_%lu_%d", GetCurrentProcessId(), i);
        snprintf(rname, sizeof(rname), "Local\\DxmSigRdy_%lu_%d", GetCurrentProcessId(), i);
        HANDLE m = CreateMutexA(NULL, FALSE, mname);
        HANDLE r = CreateEventA(NULL, FALSE, FALSE, rname);
        STARTUPINFOA si = { sizeof(si) };
        PROCESS_INFORMATION pi = {0};
        snprintf(cmd, sizeof(cmd), "\"%s\" child %s %s", exe, mname, rname);
        if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) {
            printf("  FAIL: CreateProcess round %d\n", i);
            return 1;
        }
        if (WaitForSingleObject(r, 5000) != WAIT_OBJECT_0) {
            printf("  FAIL: child ready timeout round %d\n", i);
            TerminateProcess(pi.hProcess, 9);
            return 1;
        }
        TerminateProcess(pi.hProcess, 9);
        WaitForSingleObject(pi.hProcess, 5000);
        DWORD w = WaitForSingleObject(m, 5000);
        if (w == WAIT_ABANDONED) {
            pass++;
            ReleaseMutex(m);
        } else {
            printf("  FAIL: round %d expected WAIT_ABANDONED got 0x%lx\n", i, w);
        }
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        CloseHandle(r);
        CloseHandle(m);
    }
    printf("sigkill_regress: %d/%d WAIT_ABANDONED PASS\n", pass, rounds);
    return (pass == rounds) ? 0 : 1;
}
EOF

cat > "$TMP/p2_regress.c" <<'EOF'
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <stdio.h>

typedef HRESULT (WINAPI *pSetThreadDescription)(HANDLE, PCWSTR);
typedef HRESULT (WINAPI *pGetThreadDescription)(HANDLE, PWSTR *);

static int failures = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("  FAIL: %s (line %d, err=%lu)\n", msg, __LINE__, GetLastError()); failures++; return; } \
} while (0)

static DWORD WINAPI sleeper_thread(LPVOID ev) {
    WaitForSingleObject((HANDLE)ev, 5000);
    return 0;
}

static void test_thread_info_cache(void) {
    /* 1. Self GetCurrentThread() cache + value exactness */
    CHECK(SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL), "self set ABOVE");
    CHECK(GetThreadPriority(GetCurrentThread()) == THREAD_PRIORITY_ABOVE_NORMAL, "self get ABOVE");
    for (int i = 0; i < 5000; i++)
        CHECK(SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL), "self cached repeat");
    CHECK(SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL), "self set NORMAL");
    CHECK(GetThreadPriority(GetCurrentThread()) == THREAD_PRIORITY_NORMAL, "self get NORMAL");

    /* 2. Real handle cache + cross-handle coherence with GetCurrentThread() */
    HANDLE hSelf = NULL;
    CHECK(DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &hSelf, 0, FALSE, DUPLICATE_SAME_ACCESS), "dup self");
    CHECK(SetThreadPriority(hSelf, THREAD_PRIORITY_BELOW_NORMAL), "real-handle set BELOW");
    CHECK(GetThreadPriority(GetCurrentThread()) == THREAD_PRIORITY_BELOW_NORMAL, "self sees BELOW");
    for (int i = 0; i < 5000; i++)
        CHECK(SetThreadPriority(hSelf, THREAD_PRIORITY_BELOW_NORMAL), "real-handle cached repeat");
    /* Change via GetCurrentThread -> must invalidate real-handle cache */
    CHECK(SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL), "self override NORMAL");
    CHECK(SetThreadPriority(hSelf, THREAD_PRIORITY_BELOW_NORMAL), "real-handle re-apply BELOW after self override");
    CHECK(GetThreadPriority(GetCurrentThread()) == THREAD_PRIORITY_BELOW_NORMAL, "re-apply BELOW took effect");
    CHECK(SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL), "restore NORMAL");
    CloseHandle(hSelf);

    /* 3. CloseHandle reuse invalidation on real thread handle */
    HANDLE stop1 = CreateEventA(NULL, TRUE, FALSE, NULL);
    HANDLE t1 = CreateThread(NULL, 0, sleeper_thread, stop1, 0, NULL);
    CHECK(SetThreadPriority(t1, THREAD_PRIORITY_ABOVE_NORMAL), "t1 set ABOVE");
    CHECK(GetThreadPriority(t1) == THREAD_PRIORITY_ABOVE_NORMAL, "t1 get ABOVE");
    SetEvent(stop1); WaitForSingleObject(t1, 3000); CloseHandle(t1); CloseHandle(stop1);

    HANDLE stop2 = CreateEventA(NULL, TRUE, FALSE, NULL);
    HANDLE t2 = CreateThread(NULL, 0, sleeper_thread, stop2, 0, NULL);
    /* t2 often reuses t1's numeric handle value; setting ABOVE_NORMAL must NOT be falsely elided */
    CHECK(SetThreadPriority(t2, THREAD_PRIORITY_ABOVE_NORMAL), "t2 set ABOVE after reuse");
    CHECK(GetThreadPriority(t2) == THREAD_PRIORITY_ABOVE_NORMAL, "t2 get ABOVE after reuse");
    SetEvent(stop2); WaitForSingleObject(t2, 3000); CloseHandle(t2); CloseHandle(stop2);

    /* 4. SetThreadDescription TLS cache */
    HMODULE k32 = GetModuleHandleA("kernel32.dll");
    pSetThreadDescription pSet = (pSetThreadDescription)GetProcAddress(k32, "SetThreadDescription");
    pGetThreadDescription pGet = (pGetThreadDescription)GetProcAddress(k32, "GetThreadDescription");
    if (pSet && pGet) {
        for (int i = 0; i < 1000; i++)
            CHECK(SUCCEEDED(pSet(GetCurrentThread(), L"DxmWorker")), "SetThreadDescription repeat");
        PWSTR got = NULL;
        CHECK(SUCCEEDED(pGet(GetCurrentThread(), &got)) && got && wcscmp(got, L"DxmWorker") == 0, "GetThreadDescription match");
        if (got) LocalFree(got);
        CHECK(SUCCEEDED(pSet(GetCurrentThread(), L"DxmWorker2")), "SetThreadDescription change");
        got = NULL;
        CHECK(SUCCEEDED(pGet(GetCurrentThread(), &got)) && got && wcscmp(got, L"DxmWorker2") == 0, "GetThreadDescription changed match");
        if (got) LocalFree(got);
    }
    printf("  PASS: thread_info_cache\n");
}

static void test_precache_and_yield(void) {
    for (int i = 0; i < 2000; i++) {
        HANDLE e = CreateEventA(NULL, FALSE, TRUE, "Local\\DxmPrecacheEv");
        CHECK(e != NULL, "CreateEvent precache");
        HANDLE d = NULL;
        CHECK(DuplicateHandle(GetCurrentProcess(), e, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS), "Dup precache");
        HANDLE o = OpenEventA(SYNCHRONIZE | EVENT_MODIFY_STATE, FALSE, "Local\\DxmPrecacheEv");
        CHECK(o != NULL, "OpenEvent precache");
        CHECK(WaitForSingleObject(d, 0) == WAIT_OBJECT_0, "wait dup");
        SetEvent(o);
        CHECK(WaitForSingleObject(e, 0) == WAIT_OBJECT_0, "wait orig");
        CloseHandle(o); CloseHandle(d); CloseHandle(e);
    }
    for (int i = 0; i < 10000; i++) SwitchToThread();
    printf("  PASS: precache_and_yield\n");
}

int main(void) {
    test_thread_info_cache();
    test_precache_and_yield();
    printf("p2_regress: %s (%d failures)\n", failures ? "FAILED" : "ALL PASS", failures);
    return failures ? 1 : 0;
}
EOF

echo "==> Compiling regression binaries with $(basename "$CC")"
"$CC" -O2 "$TMP/sync_regress.c" -o "$TMP/sync_regress.exe"
"$CC" -O2 "$TMP/sigkill_regress.c" -o "$TMP/sigkill_regress.exe"
"$CC" -O2 "$TMP/p2_regress.c" -o "$TMP/p2_regress.exe"

echo "==> [1/4] sync_regress under DXMsync (WINEDXMSYNC=1)"
WINEPREFIX="$TMP/pfx_dxm" WINEDEBUG=-all WINEDXMSYNC=1 "$WINE" "$TMP/sync_regress.exe"

echo "==> [2/4] sigkill_regress under DXMsync (WINEDXMSYNC=1)"
WINEPREFIX="$TMP/pfx_dxm" WINEDEBUG=-all WINEDXMSYNC=1 "$WINE" "$TMP/sigkill_regress.exe"

echo "==> [3/4] p2_regress under DXMsync (WINEDXMSYNC=1)"
WINEPREFIX="$TMP/pfx_dxm" WINEDEBUG=-all WINEDXMSYNC=1 "$WINE" "$TMP/p2_regress.exe"

echo "==> [4/4] sync_regress under Protium fsync fallback (WINEFSYNC=1 WINEDXMSYNC=0)"
WINEPREFIX="$TMP/pfx_fsync" WINEDEBUG=-all WINEFSYNC=1 WINEDXMSYNC=0 "$WINE" "$TMP/sync_regress.exe"

echo "ALL WINE SYNC REGRESSION TESTS PASSED"

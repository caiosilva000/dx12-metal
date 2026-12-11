// keysend.exe: presses keys in a running game (Unreal, REDengine, Elden Ring) under the same Wine prefix (for testing
// without a keyboard). Usage: keysend.exe enter down up left right esc space f1..f12 w a s d wait:MS hold:KEY:MS
//   mouse:DX:DY[:STEPS]  relative mouse move in STEPS steps (camera turn)
//   click:X:Y            left click at client pixel (X, Y)
//   keysend.exe list     prints every top-level window (hidden dialogs, disabled owners)
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static WORD vk_of(const char *k) {
  if (!strcmp(k, "enter")) return VK_RETURN;
  if (!strcmp(k, "esc")) return VK_ESCAPE;
  if (!strcmp(k, "space")) return VK_SPACE;
  if (!strcmp(k, "up")) return VK_UP;
  if (!strcmp(k, "down")) return VK_DOWN;
  if (!strcmp(k, "left")) return VK_LEFT;
  if (!strcmp(k, "right")) return VK_RIGHT;
  if (!strcmp(k, "tab")) return VK_TAB;
  if (!strcmp(k, "shift")) return VK_LSHIFT;
  if (!strcmp(k, "ctrl")) return VK_LCONTROL;
  if (!strcmp(k, "alt")) return VK_LMENU;
  if ((k[0] == 'f' || k[0] == 'F') && atoi(k + 1) >= 1 && atoi(k + 1) <= 12) return (WORD)(VK_F1 + atoi(k + 1) - 1);
  if (strlen(k) == 1) return (WORD)toupper(k[0]);
  return 0;
}

static void key(HWND w, WORD vk, int down) {
  INPUT in = {0};
  in.type = INPUT_KEYBOARD;
  in.ki.wVk = vk;
  in.ki.wScan = (WORD)MapVirtualKeyA(vk, MAPVK_VK_TO_VSC);
  in.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
  if (vk == VK_UP || vk == VK_DOWN || vk == VK_LEFT || vk == VK_RIGHT) in.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
  SendInput(1, &in, sizeof(in));
}

static BOOL CALLBACK list_one(HWND h, LPARAM lp) {
  char cls[128] = "", title[256] = "";
  DWORD pid = 0, tid = GetWindowThreadProcessId(h, &pid);
  RECT r = {0};
  GetClassNameA(h, cls, sizeof(cls));
  GetWindowTextA(h, title, sizeof(title));
  GetWindowRect(h, &r);
  printf("hwnd %p pid %lu tid %lu %s%s class \"%s\" title \"%s\" rect %ld,%ld %ldx%ld owner %p\n", (void *)h,
         pid, tid, IsWindowVisible(h) ? "visible" : "hidden", IsWindowEnabled(h) ? "" : " DISABLED", cls, title,
         r.left, r.top, r.right - r.left, r.bottom - r.top, (void *)GetWindow(h, GW_OWNER));
  (void)lp;
  return TRUE;
}

static BOOL CALLBACK find_elden_ring(HWND h, LPARAM lp) {
  char cls[128] = "";
  GetClassNameA(h, cls, sizeof(cls));
  if (strncmp(cls, "ELDEN RING", 10) || !IsWindowVisible(h)) return TRUE;
  *(HWND *)lp = h;
  return FALSE;
}

typedef struct {
  HWND best;
  long best_area;
} WinPick;

static BOOL CALLBACK find_named_game(HWND h, LPARAM lp) {
  if (!IsWindowVisible(h) || !IsWindowEnabled(h)) return TRUE;
  char title[256] = "";
  GetWindowTextA(h, title, sizeof(title));
  if (strstr(title, "Devil May Cry") || strstr(title, "Grim Dawn")) {
    *(HWND *)lp = h;
    return FALSE;
  }
  return TRUE;
}

static BOOL CALLBACK find_largest_game(HWND h, LPARAM lp) {
  if (!IsWindowVisible(h) || !IsWindowEnabled(h)) return TRUE;
  char cls[128] = "", title[256] = "";
  GetClassNameA(h, cls, sizeof(cls));
  GetWindowTextA(h, title, sizeof(title));
  if (!strcmp(cls, "Default IME") || !strcmp(cls, "MSCTFIME UI") || !strcmp(cls, "Progman") ||
      !strcmp(cls, "Shell_TrayWnd") || !strcmp(title, "Steam") || !strcmp(title, "Wine"))
    return TRUE;
  RECT r = {0};
  GetWindowRect(h, &r);
  long w = r.right - r.left, hh = r.bottom - r.top;
  if (w < 600 || hh < 400) return TRUE;
  WinPick *p = (WinPick *)lp;
  if (w * hh > p->best_area) {
    p->best = h;
    p->best_area = w * hh;
  }
  return TRUE;
}

int main(int argc, char **argv) {
  if (argc > 1 && !strcmp(argv[1], "list")) { // every top-level window (finds hidden modal dialogs)
    printf("foreground %p\n", (void *)GetForegroundWindow());
    EnumWindows(list_one, 0);
    return 0;
  }
  HWND w = FindWindowA("UnrealWindow", NULL);
  if (!w) w = FindWindowA("W2ViewportClass", NULL); // Cyberpunk 2077 (REDengine)
  if (!w) EnumWindows(find_elden_ring, (LPARAM)&w);    // Elden Ring: class "ELDEN RING™"
  if (!w) EnumWindows(find_named_game, (LPARAM)&w);    // Devil May Cry 5, Grim Dawn
  if (!w) {
    WinPick p = {NULL, 0};
    EnumWindows(find_largest_game, (LPARAM)&p);
    w = p.best;
  }
  if (!w) { printf("no game window found\n"); return 1; }
  SetForegroundWindow(w); SetActiveWindow(w); SetFocus(w);
  for (int i = 1; i < argc; i++) {
    const char *a = argv[i];
    if (!strncmp(a, "wait:", 5)) { Sleep(atoi(a + 5)); continue; }
    if (!strncmp(a, "click:", 6)) {
      POINT p = {0, 0};
      sscanf(a + 6, "%ld:%ld", &p.x, &p.y);
      ClientToScreen(w, &p);
      SetForegroundWindow(w);
      SetCursorPos(p.x - 4, p.y); Sleep(100);
      INPUT in = {0};
      in.type = INPUT_MOUSE;
      for (int k = 0; k < 4; k++) { // real move events too: games that track raw deltas see the pointer arrive
        in.mi.dx = 1; in.mi.dy = 0; in.mi.dwFlags = MOUSEEVENTF_MOVE; SendInput(1, &in, sizeof(in)); Sleep(30);
      }
      SetCursorPos(p.x, p.y); Sleep(250);
      in.mi.dx = 0;
      in.type = INPUT_MOUSE;
      in.mi.dwFlags = MOUSEEVENTF_LEFTDOWN; SendInput(1, &in, sizeof(in)); Sleep(80);
      in.mi.dwFlags = MOUSEEVENTF_LEFTUP; SendInput(1, &in, sizeof(in)); Sleep(150);
      printf("click %ld %ld\n", p.x, p.y);
      continue;
    }
    if (!strncmp(a, "mouse:", 6)) {
      int dx = 0, dy = 0, steps = 20;
      sscanf(a + 6, "%d:%d:%d", &dx, &dy, &steps);
      if (steps < 1) steps = 1;
      SetForegroundWindow(w);
      for (int k = 0; k < steps; k++) {
        INPUT in = {0};
        in.type = INPUT_MOUSE;
        in.mi.dx = dx / steps;
        in.mi.dy = dy / steps;
        in.mi.dwFlags = MOUSEEVENTF_MOVE;
        SendInput(1, &in, sizeof(in));
        Sleep(16);
      }
      printf("mouse %d %d\n", dx, dy);
      continue;
    }
    int ms = 80;
    char name[32];
    if (!strncmp(a, "hold:", 5)) {
      const char *c = strchr(a + 5, ':');
      size_t n = c ? (size_t)(c - (a + 5)) : strlen(a + 5);
      if (n >= sizeof(name)) n = sizeof(name) - 1;
      memcpy(name, a + 5, n); name[n] = 0;
      if (c) ms = atoi(c + 1);
    } else {
      snprintf(name, sizeof(name), "%s", a);
    }
    if (!strcmp(name, "lmb") || !strcmp(name, "rmb")) {
      INPUT in = {0};
      in.type = INPUT_MOUSE;
      DWORD downf = !strcmp(name, "lmb") ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_RIGHTDOWN;
      DWORD upf = !strcmp(name, "lmb") ? MOUSEEVENTF_LEFTUP : MOUSEEVENTF_RIGHTUP;
      SetForegroundWindow(w);
      in.mi.dwFlags = downf; SendInput(1, &in, sizeof(in)); Sleep(ms);
      in.mi.dwFlags = upf; SendInput(1, &in, sizeof(in)); Sleep(150);
      printf("pressed %s\n", name);
      continue;
    }
    WORD vk = vk_of(name);
    if (!vk) { printf("unknown key %s\n", name); continue; }
    SetForegroundWindow(w);
    key(w, vk, 1); Sleep(ms); key(w, vk, 0); Sleep(150);
    printf("pressed %s\n", name);
  }
  return 0;
}

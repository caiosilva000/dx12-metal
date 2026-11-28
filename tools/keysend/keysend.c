// keysend.exe: presses keys in a running Unreal game under the same Wine prefix (for testing
// without a keyboard). Usage: keysend.exe enter down up left right esc space w a s d wait:MS hold:KEY:MS
//   mouse:DX:DY[:STEPS]  relative mouse move in STEPS steps (camera turn)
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

int main(int argc, char **argv) {
  HWND w = FindWindowA("UnrealWindow", NULL);
  if (!w) { printf("no UnrealWindow\n"); return 1; }
  SetForegroundWindow(w); SetActiveWindow(w); SetFocus(w);
  for (int i = 1; i < argc; i++) {
    const char *a = argv[i];
    if (!strncmp(a, "wait:", 5)) { Sleep(atoi(a + 5)); continue; }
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
    WORD vk = vk_of(name);
    if (!vk) { printf("unknown key %s\n", name); continue; }
    SetForegroundWindow(w);
    key(w, vk, 1); Sleep(ms); key(w, vk, 0); Sleep(150);
    printf("pressed %s\n", name);
  }
  return 0;
}

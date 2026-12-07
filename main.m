// awj tweak: 小逸 GM 面板（原生 UIKit）
// 编译: xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=13.0 \
//         -dynamiclib -O2 -fblocks -o awj.dylib main.c
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

#ifndef RTLD_NOLOAD
#define RTLD_NOLOAD 0x10
#endif

static UIButton* g_awj_ball;
static UIView*   g_awj_panel;
static void awj_build_ui(void);
static void gm_call2(int idx, int quiet);
static void lic_activate_dialog(UIViewController* vc, void (^done)(BOOL, NSString*));
static void do_set_speed(float rate);
static void awj_tap_ratio(float rx, float ry);
static void awj_toggle_panel(void);

static volatile float g_spd_saved = 0;  // 记忆的加速倍率（>1 自动应用）
static volatile int g_t_sp  = 0;   // 无限银币/SP（持续，按钮 0）
static volatile int g_t_inv = 0;   // 无敌（持续，按钮 1）

#define TAG "[AWJ] "
static FILE* g_log;
static void log_file(void) {
    if (g_log) return;
    const char* home = getenv("HOME");
    char path[512];
    if (home) snprintf(path, sizeof(path), "%s/Documents/awj.log", home);
    else snprintf(path, sizeof(path), "/tmp/awj.log");
    g_log = fopen(path, "a");
}

#include <stdarg.h>
static void log_msg(const char* fmt, ...) {
    char buf[80];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    log_file();
    if (g_log) { fprintf(g_log, TAG "%s\n", buf); fflush(g_log); }
    NSLog(@"[AWJ] %s", buf);
}
#define LOG(...) log_msg(__VA_ARGS__)

// ---------------- il2cpp 接口 ----------------
static void*            (*x_domain_get)(void);
static void**           (*x_domain_get_assemblies)(void*, size_t*);
static void*            (*x_assembly_get_image)(void*);
static const char*      (*x_image_get_name)(void*);
static void*            (*x_class_from_name)(void*, const char*, const char*);
static void*            (*x_class_get_method_from_name)(void*, const char*, int);
static void*            (*x_object_get_class)(void*);
static void*            (*x_class_get_field_from_name)(void*, const char*);
static void             (*x_field_static_get_value)(void*, void*);
static void             (*x_field_get_value)(void*, void*, void*);
static void             (*x_field_set_value)(void*, void*, void*);
static void*            (*x_string_new)(const char*);
static void*            (*x_runtime_invoke)(void*, void*, void**, void**);
static void*            (*x_class_get_type)(void*);
static void*            (*x_type_get_object)(void*);

static void lic_post(NSString* path, NSDictionary* body, void (^cb)(NSDictionary*));
static NSString* awj_device_id(void);

static void* sym(const char* name) {
    void* p = dlsym(RTLD_DEFAULT, name);
    if (p) return p;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char* in = _dyld_get_image_name(i);
        if (!in || !strstr(in, "UnityFramework")) continue;
        void* h = dlopen(in, RTLD_LAZY | RTLD_NOLOAD);
        if (!h) h = dlopen(in, RTLD_LAZY);
        if (!h) continue;
        p = dlsym(h, name);
        if (p) return p;
    }
    return NULL;
}

#define RESOLVE(var, name) do { var = (void*)sym(name); if (!var) { LOG("missing %s", name); } } while (0)

static int resolve_api(void) {
    RESOLVE(x_domain_get, "il2cpp_domain_get");
    RESOLVE(x_domain_get_assemblies, "il2cpp_domain_get_assemblies");
    RESOLVE(x_assembly_get_image, "il2cpp_assembly_get_image");
    RESOLVE(x_image_get_name, "il2cpp_image_get_name");
    RESOLVE(x_class_from_name, "il2cpp_class_from_name");
    RESOLVE(x_class_get_method_from_name, "il2cpp_class_get_method_from_name");
    RESOLVE(x_object_get_class, "il2cpp_object_get_class");
    RESOLVE(x_class_get_field_from_name, "il2cpp_class_get_field_from_name");
    RESOLVE(x_field_static_get_value, "il2cpp_field_static_get_value");
    RESOLVE(x_field_get_value, "il2cpp_field_get_value");
    RESOLVE(x_field_set_value, "il2cpp_field_set_value");
    RESOLVE(x_runtime_invoke, "il2cpp_runtime_invoke");
    RESOLVE(x_class_get_type, "il2cpp_class_get_type");
    RESOLVE(x_type_get_object, "il2cpp_type_get_object");
    RESOLVE(x_string_new, "il2cpp_string_new");
    return x_domain_get && x_runtime_invoke && x_class_from_name;
}

// ---------------- 游戏对象 ----------------
static void* g_image;
static void* g_dv_class;           // BattleDebugActionView 类
static void* g_main_panel_field;   // BattleDefine.mainPanel (static)
static void* g_view_field;         // BattleMainPanel.battleDebugActionView
static void* g_m_kill_monster;     // BattleDebugActionView.OnKillMonster
static void* g_m_place_hero;       // BattleDebugActionView.OnPlaceHeroClick
static void* g_f_hero_input;       // BattleDebugActionView.placeHeroInput
static void* g_m_unlock_grid;      // BattleDebugActionView.OnUnlockAllGridClick
static void* g_bpvp_field;         // BaseViewExtend.battlePvpProxy (static)
static void* g_m_set_result;       // BattlePvpProxy.SetBattleResult(BattleResult, bool)
static void* g_f_enemy_life;       // BattlePvpProxy.enemyLife
static void* g_f_enemy_life_enc;   // BattlePvpProxy.enemyLifeEncrypt
static void* g_f_battle_result;    // BattlePvpProxy.result
static void* g_bproxy_field;       // BattlePvpProxy.battleProxy (instance)
static void* g_f_pet_wave_time;             // protectPetWaveStartTime
static void* g_m_is_pvp;           // BattleProxy.IsPvp()
static void* g_level_field;        // BaseViewExtend.battleLevelProxy (static)
static void* g_maxround_field;     // BattleLevelProxy.maxRound
static void* g_round_field;        // BattlePvpProxy.round
static void* g_ls_field;           // BaseViewExtend.battleLockStepCtrl (static)
static void* g_m_set_speed;        // BattleLockStepCtrl.SetSpeedUpRate(float)
static void* g_m_set_timescale;    // UnityEngine.Time.set_timeScale(float)
static void* g_maxframes_field;    // BattleLockStepCtrl.maxLogicFramesPerTick
static void* g_speed_field;        // BattleLockStepCtrl.speedUpRate
static void* g_lua_input_field;    // BattleDebugActionView.luaCodeInput
static void* g_m_exec_lua;         // BattleDebugActionView.OnExecuteLuaClick
static void* g_proxy_field;        // BattleReduceHpCtrl.battleEntityProxy

static void* class_of(void* image, const char* name) {
    return x_class_from_name(image, "Game.Bussiness", name);
}

static void* find_image(const char* prefix) {
    void* d = x_domain_get();
    if (!d) return NULL;
    size_t cnt = 0;
    void** asms = x_domain_get_assemblies(d, &cnt);
    if (!asms) return NULL;

    void* exact = NULL;
    void* loose = NULL;
    for (size_t i = 0; i < cnt; i++) {
        void* img = x_assembly_get_image(asms[i]);
        if (!img) continue;
        const char* nm = x_image_get_name(img);
        if (!nm) continue;

        if (strcmp(nm, "Assembly-CSharp.dll") == 0) exact = img;
        else if (!loose && !strstr(nm, "firstpass") &&
                 strncmp(nm, prefix, strlen(prefix)) == 0) loose = img;
    }
    return exact ? exact : loose;
}

static void* find_image_exact(const char* name) {
    void* d = x_domain_get();
    if (!d) return NULL;
    size_t cnt = 0;
    void** asms = x_domain_get_assemblies(d, &cnt);
    if (!asms) return NULL;
    for (size_t i = 0; i < cnt; i++) {
        void* img = x_assembly_get_image(asms[i]);
        if (!img) continue;
        const char* nm = x_image_get_name(img);
        if (nm && strcmp(nm, name) == 0) return img;
    }
    return NULL;
}

// ---------------- GM 方法表 ----------------
typedef struct {
    const char* title;
    const char* method;
    int argc;
    int arg;
} GmBtn;

static const GmBtn kGmBtns[] = {
    {"无限银币",              "OnSpClick", 0, 0},
    {"无敌",                  "OnSelfInvulnerableStationClick", 0, 0},
};

#define GM_BTN_COUNT ((int)(sizeof(kGmBtns) / sizeof(kGmBtns[0])))
static void* g_gm_fn[GM_BTN_COUNT];

static int g_miss_logged = 0;

static int resolve_game(void) {
    g_image = find_image("Assembly-CSharp");
    if (!g_image) {
        if (g_miss_logged < 3) { g_miss_logged++; LOG("miss: no Assembly-CSharp image"); }
        return 0;
    }

    void* bd  = class_of(g_image, "BattleDefine");
    void* mp  = class_of(g_image, "BattleMainPanel");
    void* dv  = class_of(g_image, "BattleDebugActionView");
    void* rc  = class_of(g_image, "BattleReduceHpCtrl");
    void* ep  = class_of(g_image, "BattleEntityProxy");
    if (!bd || !mp || !dv || !rc || !ep) {
        if (g_miss_logged < 3) {
            g_miss_logged++;
            LOG("miss class check");
        }
        return 0;
    }

    g_main_panel_field = x_class_get_field_from_name(bd, "mainPanel");
    g_view_field       = x_class_get_field_from_name(mp, "battleDebugActionView");
    g_proxy_field      = x_class_get_field_from_name(rc, "battleEntityProxy");
    if (!g_main_panel_field || !g_view_field || !g_proxy_field) return 0;

    void* m1 = x_class_get_method_from_name(dv, "OnKillMonster", 0);
    void* m2 = x_class_get_method_from_name(dv, "OnCheatClick", 0);
    void* m3 = x_class_get_method_from_name(dv, "OnKillRobotClick", 1);
    void* m4 = x_class_get_method_from_name(ep, "GetEntity", 1);
    if (!m1 || !m2 || !m3 || !m4) return 0;
    g_m_kill_monster = m1;
    g_dv_class = dv;

    void* bve = class_of(g_image, "BaseViewExtend");
    void* bpp = class_of(g_image, "BattlePvpProxy");
    void* bp  = class_of(g_image, "BattleProxy");
    if (bve) g_bpvp_field = x_class_get_field_from_name(bve, "battlePvpProxy");
    if (bpp) {
        g_m_set_result = x_class_get_method_from_name(bpp, "SetBattleResult", 2);
        g_bproxy_field = x_class_get_field_from_name(bpp, "battleProxy");
        g_f_pet_wave_time = x_class_get_field_from_name(bpp, "protectPetWaveStartTime");
        g_f_enemy_life = x_class_get_field_from_name(bpp, "enemyLife");
        g_f_enemy_life_enc = x_class_get_field_from_name(bpp, "enemyLifeEncrypt");
        g_f_battle_result = x_class_get_field_from_name(bpp, "result");
        LOG("win fields: life=%d enc=%d result=%d", g_f_enemy_life != NULL,
            g_f_enemy_life_enc != NULL, g_f_battle_result != NULL);
    }
    if (bp) g_m_is_pvp = x_class_get_method_from_name(bp, "IsPvp", 0);

    g_lua_input_field = x_class_get_field_from_name(dv, "luaCodeInput");
    g_m_exec_lua = x_class_get_method_from_name(dv, "OnExecuteLuaClick", 0);
    g_m_place_hero = x_class_get_method_from_name(dv, "OnPlaceHeroClick", 0);
    g_f_hero_input = x_class_get_field_from_name(dv, "placeHeroInput");
    g_m_unlock_grid = x_class_get_method_from_name(dv, "OnUnlockAllGridClick", 0);
    if (!g_m_unlock_grid) g_m_unlock_grid = x_class_get_method_from_name(dv, "OnHelpOpenGridClick", 0);
    LOG("hero api: place=%d input=%d grid=%d", g_m_place_hero != NULL, g_f_hero_input != NULL, g_m_unlock_grid != NULL);
    LOG("cmd box: field=%d method=%d strnew=%d", g_lua_input_field != NULL,
        g_m_exec_lua != NULL, x_string_new != NULL);

    void* lsc = class_of(g_image, "BattleLockStepCtrl");
    if (bve) g_ls_field = x_class_get_field_from_name(bve, "battleLockStepCtrl");
    if (lsc) {
        g_m_set_speed = x_class_get_method_from_name(lsc, "SetSpeedUpRate", 1);
        g_maxframes_field = x_class_get_field_from_name(lsc, "maxLogicFramesPerTick");
        g_speed_field = x_class_get_field_from_name(lsc, "speedUpRate");
    }
    LOG("speed api: ls=%d m=%d rate=%d max=%d", g_ls_field != NULL,
        g_m_set_speed != NULL, g_speed_field != NULL, g_maxframes_field != NULL);

    void* tcls = NULL;
    void* core_img = find_image_exact("UnityEngine.CoreModule.dll");
    if (core_img) tcls = x_class_from_name(core_img, "UnityEngine", "Time");
    if (!tcls) {
        void* d0 = x_domain_get();
        size_t n0 = 0;
        void** asms0 = d0 ? x_domain_get_assemblies(d0, &n0) : NULL;
        for (size_t i = 0; asms0 && i < n0 && !tcls; i++) {
            void* img = x_assembly_get_image(asms0[i]);
            if (img) tcls = x_class_from_name(img, "UnityEngine", "Time");
        }
    }
    if (tcls) g_m_set_timescale = x_class_get_method_from_name(tcls, "set_timeScale", 1);
    LOG("timescale api: cls=%d setter=%d", tcls != NULL, g_m_set_timescale != NULL);

    void* blp = class_of(g_image, "BattleLevelProxy");
    if (bve) g_level_field = x_class_get_field_from_name(bve, "battleLevelProxy");
    if (blp) g_maxround_field = x_class_get_field_from_name(blp, "maxRound");
    if (bpp) g_round_field = x_class_get_field_from_name(bpp, "round");
    int gm_ok = 0;
    for (int i = 0; i < GM_BTN_COUNT; i++) {
        g_gm_fn[i] = x_class_get_method_from_name(dv, kGmBtns[i].method, kGmBtns[i].argc);
        if (g_gm_fn[i]) gm_ok++;
    }
    LOG("set_result=%d is_pvp=%d gm=%d/%d", g_m_set_result != NULL,
        g_m_is_pvp != NULL, gm_ok, GM_BTN_COUNT);

    LOG("game resolved");
    return 1;
}

static void* view(void) {
    if (!g_main_panel_field) return NULL;
    void* panel = NULL;
    x_field_static_get_value(g_main_panel_field, &panel);
    if (!panel) return NULL;
    void* v = NULL;
    x_field_get_value(panel, g_view_field, &v);   // (obj, field, out)
    return v;
}

static void invoke0(void* method, void* obj, const char* what) {
    if (!method) return;
    void* exc = NULL;
    x_runtime_invoke(method, obj, NULL, &exc);
    if (exc) LOG("%s exception", what);
}

// ---------------- 命令 ----------------
static volatile int g_auto = 0;
static volatile int g_push = 0;   // 自动推关（安卓同款节奏）
static volatile int g_pending = 0;


static void do_clear(void) {
    void* v = view();
    if (!v) { LOG("clear: no view (not in battle?)"); return; }
    invoke0(g_m_kill_monster, v, "clear");
    LOG("clear done");
}


static int is_pvp_battle(void) {
    // 返回 1=PVP, 0=非PVP, -1=无法判断
    if (!g_bpvp_field || !g_bproxy_field || !g_m_is_pvp) return -1;
    void* proxy = NULL;
    x_field_static_get_value(g_bpvp_field, &proxy);
    if (!proxy) return -1;
    void* bp = NULL;
    x_field_get_value(proxy, g_bproxy_field, &bp);
    if (!bp) return -1;
    void* exc = NULL;
    void* r = x_runtime_invoke(g_m_is_pvp, bp, NULL, &exc);
    if (exc || !r) return -1;
    return *(uint8_t*)r ? 1 : 0;
}

// 安卓同款：直接写 BattlePvpProxy.enemyLife=0 / enemyLifeEncrypt / result=win
static int raw_win(void) {
    if (!g_bpvp_field || !g_f_enemy_life || !g_f_enemy_life_enc || !x_field_set_value) return 0;
    void* proxy = NULL;
    x_field_static_get_value(g_bpvp_field, &proxy);
    if (!proxy) return 0;
    int32_t enc = 1;
    int64_t life = 0;
    int32_t res = 1;
    x_field_set_value(proxy, g_f_enemy_life_enc, &enc);
    x_field_set_value(proxy, g_f_enemy_life, &life);
    if (g_f_battle_result) x_field_set_value(proxy, g_f_battle_result, &res);
    return 1;
}

static void do_win(void) {
    if (raw_win()) { LOG("win: raw applied"); return; }
    int pvp = is_pvp_battle();
    LOG("win: pvp=%d", pvp);

    if (pvp != 0) {
        // PVP：直接设置结果为胜利
        void* proxy = NULL;
        x_field_static_get_value(g_bpvp_field, &proxy);
        if (proxy && g_m_set_result) {
            int32_t r = 1;
            uint8_t force = 1;
            void* params[2] = { &r, &force };
            void* exc = NULL;
            x_runtime_invoke(g_m_set_result, proxy, params, &exc);
            if (!exc) { LOG("win done (pvp set_result)"); return; }
            LOG("win: set_result exception");
        }
    }

    // 非 PVP：把当前回合设为最后一回合，再清场，让游戏走正常结算
    if (g_level_field && g_maxround_field && g_round_field && x_field_set_value) {
        void* pp = NULL;
        void* lp = NULL;
        x_field_static_get_value(g_bpvp_field, &pp);
        x_field_static_get_value(g_level_field, &lp);
        if (pp && lp) {
            int32_t cur = 0;
            x_field_get_value(pp, g_round_field, &cur);
            int32_t mr = 9999;
            x_field_get_value(lp, g_maxround_field, &mr);
            if (cur > 0 && cur != mr) {
                int32_t set = cur;
                x_field_set_value(lp, g_maxround_field, &set);
                LOG("win: maxRound %d -> %d", mr, cur);
            } else {
                LOG("win: round=%d maxRound=%d (no change)", cur, mr);
            }
        }
    }

    void* v = view();
    if (!v) { LOG("win: no view"); return; }
    invoke0(g_m_kill_monster, v, "win-clear");
    LOG("win done (pve clear)");
}

// 主线程执行游戏调用
static void run_on_main(void (^block)(void)) {
    dispatch_async(dispatch_get_main_queue(), block);
}

// ---- 自动推关（函数调用兜底）：Facade.GetFacade(typeof(...)).GetCtrl() -> OnClickMissionLev() ----
static void* g_mui_cls;
static void* g_mui_facade_cls;
static void* g_mui_click;
static void* g_facade_get;
static void* g_facade_get_ctrl;
static void resolve_push_api(void) {
    if (g_mui_cls) return;
    if (!g_image) g_image = find_image("Assembly-CSharp");
    if (!g_image) return;
    g_mui_cls = class_of(g_image, "MainUICtrl");
    g_mui_facade_cls = class_of(g_image, "MainUIFacade");
    if (g_mui_cls) g_mui_click = x_class_get_method_from_name(g_mui_cls, "OnClickMissionLev", 0);
    void* fc = class_of(g_image, "Facade");
    if (fc) {
        g_facade_get = x_class_get_method_from_name(fc, "GetFacade", 1);
        g_facade_get_ctrl = x_class_get_method_from_name(fc, "GetCtrl", 0);
    }
    LOG("push api: mui=%d facade_cls=%d click=%d get=%d getctrl=%d", g_mui_cls != NULL,
        g_mui_facade_cls != NULL, g_mui_click != NULL, g_facade_get != NULL,
        g_facade_get_ctrl != NULL);
}

static void* awj_type_of(void* cls) {
    if (!cls || !x_class_get_type || !x_type_get_object) return NULL;
    void* t = x_class_get_type(cls);
    return t ? x_type_get_object(t) : NULL;
}

static void* awj_facade_of(void* cls) {
    void* to = awj_type_of(cls);
    if (!to || !g_facade_get) return NULL;
    void* params[1] = { to };
    void* exc = NULL;
    void* f = x_runtime_invoke(g_facade_get, NULL, params, &exc);
    return exc ? NULL : f;
}

static void push_start(void) {
    resolve_push_api();
    if (!g_mui_click) return;
    static int dbg = 0;
    void* to = awj_type_of(g_mui_facade_cls);
    if (dbg == 0) { LOG("push dbg: to=%p", to); dbg = 1; }
    void* fac = NULL;
    void* exc = NULL;
    if (to && g_facade_get) {
        void* p[1] = { to };
        fac = x_runtime_invoke(g_facade_get, NULL, p, &exc);
    }
    if (dbg == 1) { LOG("push dbg: fac=%p exc=%p", fac, exc); dbg = 2; }
    if (!fac) {
        fac = awj_facade_of(g_mui_cls);
        if (dbg == 2) { LOG("push dbg: fac2=%p", fac); dbg = 3; }
    }
    if (!fac || !g_facade_get_ctrl) return;
    if (dbg == 3) { LOG("push dbg: call GetCtrl fac=%p", fac); dbg = 4; }
    void* ctrl = NULL;
    void* e2 = NULL;
    ctrl = x_runtime_invoke(g_facade_get_ctrl, fac, NULL, &e2);
    if (dbg == 4) { LOG("push dbg: ctrl=%p exc=%p", ctrl, e2); dbg = 5; }
    if (!ctrl) return;
    if (dbg == 5) { LOG("push dbg: click ctrl=%p", ctrl); dbg = 6; }
    void* e3 = NULL;
    x_runtime_invoke(g_mui_click, ctrl, NULL, &e3);
    if (dbg == 6) { LOG("push dbg: click exc=%p", e3); dbg = 7; }
}


static void* auto_thread(void* arg) {
    (void)arg;
    int tick = 0;
    while (1) {
        tick++;
        if (g_auto && (tick & 1) == 0) {              // ~600ms
            g_pending = 1;
            run_on_main(^{
                if (g_pending) { g_pending = 0; do_clear(); }
            });
        }
        if (g_t_sp && (tick & 1) == 0) {              // ~600ms
            run_on_main(^{ gm_call2(0, 1); });        // 无限银币
        }
        if (tick % 7 == 0) {                          // ~2.1 秒
            if (g_t_inv) run_on_main(^{ gm_call2(1, 1); });   // 无敌
            if (g_spd_saved > 1.01f)
                run_on_main(^{ do_set_speed(g_spd_saved); }); // 记忆的战斗加速自动生效
        }
        // 自动推关：与安卓版同一套节奏（300ms 胜利 / 0.6s 开始挑战 / 1.5s 返回）
        if (g_push) {
            run_on_main(^{ do_win(); });
            if (!g_awj_panel) {   // 面板开着时点不到游戏，还会误触面板按钮
                if ((tick % 2) == 0) run_on_main(^{ push_start(); });          // 函数调用兜底
                if ((tick % 2) == 0) run_on_main(^{ awj_tap_ratio(0.50f, 0.845f); });
                if ((tick % 5) == 3) run_on_main(^{ awj_tap_ratio(0.50f, 0.88f); });
            }
        }
        usleep(300000);
    }
    return NULL;
}


// ---------------- 游戏内悬浮面板 ----------------
static UIWindow* g_awj_host;

static UIWindowScene* awj_scene(void) {
    for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class] &&
            s.activationState == UISceneActivationStateForegroundActive)
            return (UIWindowScene*)s;
    }
    return nil;
}

// ---- 自动推关：往游戏窗口注入点击（安卓 tapRatio 的 iOS 版） ----
typedef struct __IOHIDEvent* IOHIDEventRef;
typedef IOHIDEventRef (*FnCreateFinger)(CFAllocatorRef, uint64_t, uint32_t,
                                        uint32_t, uint32_t, int, double, double, double);
typedef IOHIDEventRef (*FnCreateDigitizer)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                           uint32_t, uint32_t, uint32_t,
                                           double, double, double, double, double,
                                           int, int);
static FnCreateFinger g_create_finger;
static FnCreateDigitizer g_create_digitizer;
static void (*g_hid_set_int)(IOHIDEventRef, uint32_t, long long);

static void ensure_hid(void) {
    if (g_create_finger || g_create_digitizer) return;
    void* h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) h = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) return;
    g_create_finger = (FnCreateFinger)dlsym(h, "IOHIDEventCreateDigitizerFingerEvent");
    g_create_digitizer = (FnCreateDigitizer)dlsym(h, "IOHIDEventCreateDigitizerEvent");
    g_hid_set_int = (void (*)(IOHIDEventRef, uint32_t, long long))
                    dlsym(h, "IOHIDEventSetIntegerValue");
}

@interface UIApplication (AWJHIDEvent)
- (void)_enqueueHIDEvent:(IOHIDEventRef)event;
@end

static UIWindow* awj_key_window(void) {
    UIWindowScene* sc = awj_scene();
    if (sc) {
        for (UIWindow* w in sc.windows) if (w.isKeyWindow) return w;
        if (sc.windows.count > 0) return sc.windows.firstObject;
    }
    for (UIWindow* w in UIApplication.sharedApplication.windows) if (w.isKeyWindow) return w;
    return UIApplication.sharedApplication.windows.firstObject;
}

static IOHIDEventRef awj_make_touch(double x, double y, int down) {
    uint64_t ts = mach_absolute_time();
    IOHIDEventRef ev = NULL;
    if (g_create_finger) {
        ev = g_create_finger(kCFAllocatorDefault, ts, 0, 2, 3, down ? 1 : 0, x, y, 0);
    }
    if (!ev && g_create_digitizer) {
        // kIOHIDDigitizerTransducerTypeHand=3, Range(1)|Touch(2)=3
        ev = g_create_digitizer(kCFAllocatorDefault, ts, 3, 0, 1, 3, 0,
                                x, y, 0, 0, 0, 1, down ? 1 : 0);
    }
    if (ev && g_hid_set_int) {
        // kIOHIDEventFieldDigitizerIsDisplayIntegrated = (11<<16)+25
        g_hid_set_int(ev, 0xB0019, 1);
    }
    return ev;
}

static void awj_tap_ratio(float rx, float ry) {
    ensure_hid();
    UIApplication* app = UIApplication.sharedApplication;
    if ((!g_create_digitizer && !g_create_finger) ||
        ![app respondsToSelector:@selector(_enqueueHIDEvent:)]) {
        static int once = 0;
        if (!once) { once = 1; LOG("tap: injector missing (dig=%d finger=%d enq=%d)",
            g_create_digitizer != NULL, g_create_finger != NULL,
            [app respondsToSelector:@selector(_enqueueHIDEvent:)]); }
        return;
    }
    UIWindow* w = awj_key_window();
    if (!w) return;
    CGSize sz = w.bounds.size;
    if (sz.width < 10 || sz.height < 10) return;
    double x = sz.width * rx, y = sz.height * ry;
    IOHIDEventRef down = awj_make_touch(x, y, 1);
    int ok = 0;
    if (down) { [app _enqueueHIDEvent:down]; CFRelease(down); ok = 1; }
    usleep(30000);
    IOHIDEventRef up = awj_make_touch(x, y, 0);
    if (up) { [app _enqueueHIDEvent:up]; CFRelease(up); }
    static long last = 0;
    long now = (long)time(NULL);
    if (now != last) {
        last = now;
        LOG("tap %.0fx%.0f at %.0f,%.0f ok=%d", (double)sz.width, (double)sz.height, x, y, ok);
    }
}

static UIButton* awj_btn(NSString* title, UIColor* bg, void (^h)(void)) {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = bg;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    b.layer.cornerRadius = 8;
    [b addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){ h(); }]
        forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static int unity_loaded(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char* nm = _dyld_get_image_name(i);
        if (nm && strstr(nm, "UnityFramework")) return 1;
    }
    return 0;
}


@interface AWJVolWatcher : NSObject
@end

@implementation AWJVolWatcher
- (void)observeValueForKeyPath:(NSString*)kp ofObject:(id)obj change:(NSDictionary*)ch context:(void*)ctx {
    if (![kp isEqualToString:@"outputVolume"]) return;
    float o = [ch[NSKeyValueChangeOldKey] floatValue];
    float n = [ch[NSKeyValueChangeNewKey] floatValue];
    if (n == o) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_awj_ball) return;
        if (n > o) {
            g_awj_ball.hidden = NO;
            LOG("vol up -> show ball");
        } else {
            g_awj_ball.hidden = YES;
            LOG("vol down -> hide ball");
        }
    });
}
@end

static AWJVolWatcher* g_vol_watcher;

static void awj_watch_volume(void) {
    AVAudioSession* s = [AVAudioSession sharedInstance];
    NSError* err = nil;
    [s setCategory:AVAudioSessionCategoryAmbient withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&err];
    [s setActive:YES error:&err];
    if (!g_vol_watcher) g_vol_watcher = [AWJVolWatcher new];
    @try {
        [s addObserver:g_vol_watcher
            forKeyPath:@"outputVolume"
               options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld
               context:NULL];
    } @catch (NSException* e) {
        LOG("vol watch failed");
    }
}

static UIImage* awj_thumb(void) {
    static UIImage* img = nil;
    if (img) return img;
    CGFloat d = 18;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(d, d), NO, 0);
    [[UIColor whiteColor] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, d, d)] fill];
    img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

// ---------------- 卡密 ----------------
static int g_lic_ok = 0;
static NSString* g_lic_exp = nil;
static NSString* g_lock_msg = nil;
static int g_lock_alerted = 0;
static int g_unbind_left = -1;

static NSString* awj_device_id(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSString* s = [d stringForKey:@"awj_device_id"];
    if (s.length == 0) {
        s = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
        if (s.length == 0) s = [[NSUUID UUID] UUIDString];
        [d setObject:s forKey:@"awj_device_id"];
    }
    return s;
}

static NSString* awj_base_url(void) {
    static NSString* cached = nil;
    if (cached) return cached;
    cached = @"https://license.xiaoyiaa.top:8443";
    return cached;
}

static void lic_post(NSString* path, NSDictionary* body, void (^cb)(NSDictionary*)) {
    NSString* urlStr = [awj_base_url() stringByAppendingString:path];
    NSURL* url = [NSURL URLWithString:urlStr];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    req.timeoutInterval = 20;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
        NSDictionary* j = nil;
        if (data) {
            id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([o isKindOfClass:NSDictionary.class]) j = o;
        }
        NSDictionary* r = j ?: @{@"ok": @NO, @"msg": @"网络错误"};
        dispatch_async(dispatch_get_main_queue(), ^{ cb(r); });
    }] resume];
}

static uint64_t awj_self_hash(void) {
    Dl_info info;
    if (!dladdr((void*)awj_self_hash, &info) || !info.dli_fbase) return 0;
    const struct mach_header_64* hdr = (const struct mach_header_64*)info.dli_fbase;
    const struct load_command* lc = (const struct load_command*)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64* seg = (const struct segment_command_64*)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                const uint8_t* p = (const uint8_t*)hdr;
                uint64_t n = seg->vmsize;
                uint64_t h = 1469598103934665603ULL;
                for (uint64_t k = 0; k < n; k++) {
                    h ^= p[k];
                    h *= 1099511628211ULL;
                }
                return h;
            }
        }
        lc = (const struct load_command*)((const uint8_t*)lc + lc->cmdsize);
    }
    return 0;
}

static double awj_now(void) { return [[NSDate date] timeIntervalSince1970]; }

// 记录服务器下发的到期时间 + 最后在线时间（防回拨用）
static void awj_save_expire(long long exp) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    if (exp > 0) [d setObject:@(exp) forKey:@"awj_license_exp_at"];
    [d setDouble:awj_now() forKey:@"awj_last_seen"];
    [d setDouble:awj_now() forKey:@"awj_last_verify"];
}

// 纯本地判定：有 token 且未到本地到期时间即放行（服务器挂/断网也能用）
static BOOL awj_local_valid(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSString* tok = [d stringForKey:@"awj_license_key"];
    if (tok.length == 0) return NO;
    double now = awj_now();
    double last = [d doubleForKey:@"awj_last_seen"];
    if (last > 0 && now + 300 < last) {          // 系统时间被回拨
        g_lock_msg = @"系统时间异常，请校准时间后重试";
        LOG("clock tampered: now=%.0f last=%.0f", now, last);
        return NO;
    }
    NSNumber* en = [d objectForKey:@"awj_license_exp_at"];
    long long exp = en ? [en longLongValue] : 0;
    return exp > 0 && (long long)now < exp;
}

static void lic_heartbeat(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSString* tok = [d stringForKey:@"awj_license_key"];
    if (tok.length == 0) tok = @"";   // 未授权也上报，便于发现破解设备
    NSString* ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
    char hb[32];
    snprintf(hb, sizeof(hb), "%016llx", (unsigned long long)awj_self_hash());
    NSString* hashStr = [NSString stringWithUTF8String:hb];
    lic_post(@"/api/heartbeat",
             @{@"token": tok, @"device": awj_device_id(), @"ver": ver, @"hash": hashStr, @"product": @"wlxq"},
             ^(NSDictionary* r){
        if ([r[@"ok"] boolValue]) {
            if (r[@"expire"] && [r[@"expire"] longLongValue] > 0) awj_save_expire([r[@"expire"] longLongValue]);
            else [[NSUserDefaults standardUserDefaults] setDouble:awj_now() forKey:@"awj_last_seen"];
            long long exp = [[NSUserDefaults standardUserDefaults] objectForKey:@"awj_license_exp_at"]
                            ? [[[NSUserDefaults standardUserDefaults] objectForKey:@"awj_license_exp_at"] longLongValue] : 0;
            g_lic_ok = (tok.length > 0 && (exp == 0 || (long long)awj_now() < exp)) ? 1 : 0;
            if (g_lic_ok) { g_lock_msg = nil; g_lock_alerted = 0; }
            return;
        }
        if (![r[@"ok"] boolValue] && [r[@"lock"] boolValue]) {
            g_lic_ok = 0;
            NSString* msg = r[@"msg"] ?: @"授权已失效";
            g_lock_msg = msg;
            LOG("heartbeat lock: %s", [msg UTF8String]);
            if (!g_lock_alerted) {
                g_lock_alerted = 1;
                dispatch_async(dispatch_get_main_queue(), ^{
                    // 关闭已打开的面板，停掉所有持续功能
                    if (g_awj_panel) { [g_awj_panel removeFromSuperview]; g_awj_panel = nil; }
                    g_auto = 0;
                    g_t_sp = 0;
                    g_t_inv = 0;
                    UIViewController* vc = g_awj_host.rootViewController;
                    if (!vc) return;
                    UIAlertController* ac = [UIAlertController alertControllerWithTitle:@"提示"
                                                                               message:g_lock_msg
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                    [ac addAction:[UIAlertAction actionWithTitle:@"输入卡密" style:UIAlertActionStyleDefault handler:^(UIAlertAction* a){
                        lic_activate_dialog(vc, ^(BOOL ok, NSString* m){ });
                    }]];
                    [vc presentViewController:ac animated:YES completion:nil];
                });
            }
        }
    });
}

static void lic_check(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSString* tok = [d stringForKey:@"awj_license_key"];
    if (tok.length == 0) { g_lic_ok = 0; return; }
    // 1) 本地先判定：服务器挂了 / 无网络也能继续用
    g_lic_ok = awj_local_valid() ? 1 : 0;
    if (g_lic_ok) g_lic_exp = [d stringForKey:@"awj_license_expire"];
    lic_post(@"/api/check", @{@"token": tok, @"device": awj_device_id(), @"product": @"wlxq"}, ^(NSDictionary* r){
        NSString* msg = r[@"msg"];
        if ([msg isEqualToString:@"网络错误"]) {           // 网络失败：保持本地判定
            LOG("check net fail, keep local=%d", g_lic_ok);
            return;
        }
        if ([r[@"ok"] boolValue]) {
            long long exp = [r[@"expire"] longLongValue];
            awj_save_expire(exp);
            g_lic_ok = (exp > 0 && (long long)awj_now() < exp) ? 1 : (exp == 0 ? 1 : 0);
            g_lic_exp = r[@"expire_text"] ?: g_lic_exp;
            if (r[@"unbind_left"]) g_unbind_left = [r[@"unbind_left"] intValue];
            [d setObject:g_lic_exp ?: @"" forKey:@"awj_license_expire"];
            if (!g_lic_ok) g_lock_msg = @"授权已到期，请续费";
        } else if ([r[@"lock"] boolValue]) {
            g_lic_ok = 0;
            g_lock_msg = r[@"msg"] ?: @"授权已失效，请购买正版";
        } else {
            g_lic_ok = 0;
            g_lock_msg = r[@"msg"] ?: @"授权无效，请重新激活";
            [d removeObjectForKey:@"awj_license_key"];
            [d removeObjectForKey:@"awj_license_exp_at"];
        }
        LOG("license check ok=%d", g_lic_ok);
    });
}

static void lic_activate_dialog2(UIViewController* vc, NSString* err, NSString* prefill,
                                 void (^done)(BOOL, NSString*));

static void lic_activate_dialog(UIViewController* vc, void (^done)(BOOL, NSString*)) {
    lic_activate_dialog2(vc, nil, nil, done);
}

static UIView*      g_lic_dlg = nil;
static UITextField* g_lic_tf = nil;
static UILabel*     g_lic_err = nil;
static void (^     g_lic_done)(BOOL, NSString*) = nil;

static void lic_close_dialog(void) {
    if (g_lic_dlg) {
        if (g_lic_tf) [g_lic_tf resignFirstResponder];
        [g_lic_dlg removeFromSuperview];
        g_lic_dlg = nil;
        g_lic_tf = nil;
        g_lic_err = nil;
    }
}

static void lic_set_error(NSString* msg) {
    if (!g_lic_err) return;
    g_lic_err.text = msg.length ? msg : @"";
    g_lic_err.hidden = (msg.length == 0);
}

static void lic_do_activate(void) {
    NSString* key = [g_lic_tf.text stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (key.length == 0) { lic_set_error(@"请输入卡密"); return; }
    lic_set_error(nil);
    LOG("activate try");
    lic_post(@"/api/activate", @{@"key": key, @"device": awj_device_id(), @"product": @"wlxq"}, ^(NSDictionary* r){
        BOOL ok = [r[@"ok"] boolValue];
        if (ok) {
            NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
            [d setObject:r[@"token"] ?: @"" forKey:@"awj_license_key"];
            [d setObject:r[@"expire_text"] ?: @"" forKey:@"awj_license_expire"];
            awj_save_expire([r[@"expire"] longLongValue]);
            g_lic_ok = 1;
            g_lic_exp = r[@"expire_text"];
            if (r[@"unbind_left"]) g_unbind_left = [r[@"unbind_left"] intValue];
            lic_heartbeat();
            LOG("activate ok=1");
            void (^cb)(BOOL, NSString*) = g_lic_done;
            lic_close_dialog();
            g_lic_done = nil;
            if (cb) cb(YES, nil);
        } else {
            NSString* em = r[@"msg"] ?: @"激活失败";
            LOG("activate ok=0: %s", [em UTF8String]);
            lic_set_error(em);
        }
    });
}

static void lic_activate_dialog2(UIViewController* vc, NSString* err, NSString* prefill,
                                 void (^done)(BOOL, NSString*)) {
    (void)vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_awj_host) return;
        if (g_lic_dlg) {
            if (prefill.length) g_lic_tf.text = prefill;
            lic_set_error(err);
            return;
        }
        if (done) g_lic_done = done;

        CGFloat w = 300, h = 226;
        CGFloat sw = g_awj_host.bounds.size.width;
        CGFloat sh = g_awj_host.bounds.size.height;
        UIView* d = [[UIView alloc] initWithFrame:CGRectMake((sw - w) / 2, sh * 0.16f, w, h)];
        d.backgroundColor = [UIColor colorWithRed:22/255.0 green:35/255.0 blue:58/255.0 alpha:0.98];
        d.layer.cornerRadius = 14;
        d.layer.borderWidth = 1;
        d.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;

        UILabel* title = [[UILabel alloc] initWithFrame:CGRectMake(0, 12, w, 24)];
        title.text = @"输入卡密";
        title.textAlignment = NSTextAlignmentCenter;
        title.textColor = UIColor.whiteColor;
        title.font = [UIFont boldSystemFontOfSize:17];
        [d addSubview:title];

        UITextField* tf = [[UITextField alloc] initWithFrame:CGRectMake(16, 46, w - 32, 38)];
        tf.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1];
        tf.textColor = UIColor.whiteColor;
        tf.tintColor = [UIColor colorWithRed:0.2 green:0.7 blue:0.6 alpha:1];
        tf.layer.cornerRadius = 8;
        tf.layer.borderWidth = 1;
        tf.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.15].CGColor;
        tf.font = [UIFont systemFontOfSize:14];
        tf.placeholder = @"卡密";
        tf.text = prefill ?: @"";
        tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 38)];
        tf.leftViewMode = UITextFieldViewModeAlways;
        [d addSubview:tf];

        UILabel* errLab = [[UILabel alloc] initWithFrame:CGRectMake(16, 88, w - 32, 16)];
        errLab.textColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1];
        errLab.font = [UIFont systemFontOfSize:12];
        errLab.text = err ?: @"";
        errLab.hidden = (err.length == 0);
        [d addSubview:errLab];

        UILabel* qq = [[UILabel alloc] initWithFrame:CGRectMake(0, 110, w, 18)];
        qq.text = @"QQ群：996078023";
        qq.textAlignment = NSTextAlignmentCenter;
        qq.textColor = UIColor.whiteColor;
        qq.font = [UIFont boldSystemFontOfSize:11];
        [d addSubview:qq];

        UIButton* closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        closeBtn.frame = CGRectMake(16, 150, 126, 40);
        closeBtn.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
        [closeBtn setTitle:@"关闭" forState:UIControlStateNormal];
        [closeBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1] forState:UIControlStateNormal];
        closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        closeBtn.layer.cornerRadius = 8;
        [closeBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
            void (^cb)(BOOL, NSString*) = g_lic_done;
            lic_close_dialog();
            g_lic_done = nil;
            if (cb) cb(NO, nil);
        }] forControlEvents:UIControlEventTouchUpInside];
        [d addSubview:closeBtn];

        UIButton* okBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        okBtn.frame = CGRectMake(158, 150, 126, 40);
        okBtn.backgroundColor = [UIColor colorWithRed:31/255.0 green:174/255.0 blue:140/255.0 alpha:1];
        [okBtn setTitle:@"激活" forState:UIControlStateNormal];
        [okBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        okBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        okBtn.layer.cornerRadius = 8;
        [okBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){ lic_do_activate(); }]
            forControlEvents:UIControlEventTouchUpInside];
        [d addSubview:okBtn];

        [g_awj_host addSubview:d];
        g_lic_dlg = d;
        g_lic_tf = tf;
        g_lic_err = errLab;
        [tf becomeFirstResponder];
    });
}

static void ensure_resolved(void) {
    if (!unity_loaded()) return;
    if (!x_domain_get) resolve_api();
    if (!g_m_kill_monster && x_domain_get) resolve_game();
}

static void gm_call2(int idx, int quiet) {
    ensure_resolved();
    if (!g_gm_fn[idx] && g_dv_class)
        g_gm_fn[idx] = x_class_get_method_from_name(g_dv_class, kGmBtns[idx].method, kGmBtns[idx].argc);
    void* v = view();
    if (!v) { LOG("gm %s: no view", kGmBtns[idx].method); return; }
    void* fn = g_gm_fn[idx];
    if (!fn) { LOG("gm %s: missing", kGmBtns[idx].method); return; }
    void* exc = NULL;
    if (kGmBtns[idx].argc > 0) {
        int32_t a = kGmBtns[idx].arg;
        void* params[1] = { &a };
        x_runtime_invoke(fn, v, params, &exc);
    } else {
        x_runtime_invoke(fn, v, NULL, &exc);
    }
    if (exc) LOG("gm %s exc", kGmBtns[idx].method);
    else if (!quiet) LOG("gm: %s ok", kGmBtns[idx].method);
}

static void gm_call(int idx) { gm_call2(idx, 0); }

// 召唤英雄：往 placeHeroInput 填 "<名字> <星级>" 再点上阵按钮
static void do_summon_hero(const char* text) {
    ensure_resolved();
    void* v = view();
    if (!v) { LOG("summon(%s): no view (not in battle?)", text); return; }
    if (!g_m_place_hero || !g_f_hero_input) { LOG("summon(%s): api missing", text); return; }
    void* inp = NULL;
    x_field_get_value(v, g_f_hero_input, &inp);
    if (!inp) { LOG("summon(%s): no input object", text); return; }
    void* cls = x_object_get_class(inp);
    void* setter = cls ? x_class_get_method_from_name(cls, "set_text", 1) : NULL;
    if (!setter) { LOG("summon(%s): no set_text", text); return; }
    void* s = x_string_new(text);
    void* p[1] = { s };
    void* e = NULL;
    x_runtime_invoke(setter, inp, p, &e);
    LOG("summon(%s): set_text exc=%d", text, e != NULL);
    if (e) return;
    void* e2 = NULL;
    x_runtime_invoke(g_m_place_hero, v, NULL, &e2);
    LOG("summon(%s): click exc=%d", text, e2 != NULL);
}

// 扩建城墙格子
static void do_unlock_grid(void) {
    ensure_resolved();
    void* v = view();
    if (!v) { LOG("grid: no view"); return; }
    if (!g_m_unlock_grid && g_dv_class)
        g_m_unlock_grid = x_class_get_method_from_name(g_dv_class, "OnUnlockAllGridClick", 0);
    if (!g_m_unlock_grid && g_dv_class)
        g_m_unlock_grid = x_class_get_method_from_name(g_dv_class, "OnHelpOpenGridClick", 0);
    if (!g_m_unlock_grid) { LOG("grid: api missing"); return; }
    void* e = NULL;
    x_runtime_invoke(g_m_unlock_grid, v, NULL, &e);
    LOG("grid: exc=%d", e != NULL);
}

static void exec_cmd(const char* cmd) {
    void* v = view();
    if (!v) { LOG("cmd: no view"); return; }
    if (!g_lua_input_field || !g_m_exec_lua || !x_string_new) { LOG("cmd: api missing"); return; }
    void* inp = NULL;
    x_field_get_value(v, g_lua_input_field, &inp);
    if (!inp) { LOG("cmd: no input field"); return; }
    void* cls = x_object_get_class(inp);
    void* setter = cls ? x_class_get_method_from_name(cls, "set_text", 1) : NULL;
    if (!setter) { LOG("cmd: no set_text"); return; }
    void* s = x_string_new(cmd);
    void* params[1] = { s };
    void* exc = NULL;
    x_runtime_invoke(setter, inp, params, &exc);
    if (exc) { LOG("cmd: set text exc"); return; }
    exc = NULL;
    x_runtime_invoke(g_m_exec_lua, v, NULL, &exc);
    LOG("cmd: %s exc=%d", cmd, exc != NULL);
}

static void do_set_speed(float rate) {
    if (rate <= 0) rate = 1;
    if (!g_ls_field || !g_m_set_speed) { LOG("speed: missing api"); return; }
    void* ls = NULL;
    x_field_static_get_value(g_ls_field, &ls);
    if (!ls) { LOG("speed: no lockstep ctrl"); return; }
    float r = rate;
    void* params[1] = { &r };
    void* exc = NULL;
    x_runtime_invoke(g_m_set_speed, ls, params, &exc);
    if (g_maxframes_field && x_field_set_value) {
        int32_t mf = (int)(rate * 8);
        if (mf < 8) mf = 8;
        if (mf > 64) mf = 64;
        x_field_set_value(ls, g_maxframes_field, &mf);
    }
    float back = -1;
    if (g_speed_field && x_field_get_value) x_field_get_value(ls, g_speed_field, &back);
    LOG("speed set %.1f -> readback %.1f exc=%d", rate, back, exc != NULL);
}

// ---- 拖动支持 ----
@interface AWJPan : NSObject
@property (nonatomic, weak) UIView* target;
- (void)handlePan:(UIPanGestureRecognizer*)g;
@end

@implementation AWJPan
- (void)handlePan:(UIPanGestureRecognizer*)g {
    UIView* v = self.target;
    if (!v) return;
    CGPoint t = [g translationInView:v.superview];
    v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    [g setTranslation:CGPointZero inView:v.superview];
}
@end

static NSMutableArray* g_panKeep;

static void awj_make_draggable(UIView* handle, UIView* target) {
    if (!g_panKeep) g_panKeep = [NSMutableArray array];
    AWJPan* ph = [AWJPan new];
    ph.target = target;
    [g_panKeep addObject:ph];
    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:ph action:@selector(handlePan:)];
    [handle addGestureRecognizer:pan];
}

static UIColor* awj_off_color(void) { return [UIColor colorWithRed:34/255.0 green:48/255.0 blue:74/255.0 alpha:1]; }
static UIColor* awj_on_color(void)  { return [UIColor colorWithRed:31/255.0 green:174/255.0 blue:140/255.0 alpha:1]; }

static void awj_flash(UIButton* b) {
    b.backgroundColor = awj_on_color();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ b.backgroundColor = awj_off_color(); });
}

static UITapGestureRecognizer* g_awj_tap_out;

// ---- 宠物倒计时：到点执行一次 PVP 判胜 ----
static volatile int cdRunning = 0, cdRemain = 0, cdAuto = 0, cdLastPet = 0;
static int cdMinCfg = 3, cdSecCfg = 0;
static volatile int g_pet_mode = 1;   // 服务器下发：0=关闭宠物自动判定，非0=开启
static UILabel* cdBtnLab2 = nil;


// 保卫宠物判定：只看 protectPetWaveStartTime（波次开始时间）
// 大厅 / 主线 / 退出战斗后恒为 0，只有保卫宠物开打才有值
static int is_pet_battle(void) {
    if (g_pet_mode == 0) return 0;              // 服务器可远程关闭
    if (!g_bpvp_field || !g_f_pet_wave_time) return 0;
    if (!x_field_static_get_value || !x_field_get_value) return 0;
    void* pp = NULL;
    x_field_static_get_value(g_bpvp_field, &pp);
    if (!pp) return 0;
    int64_t pwave = 0;
    x_field_get_value(pp, g_f_pet_wave_time, &pwave);
    return pwave != 0;
}

static void cd_update_label(void) {
    if (!cdBtnLab2) return;
    NSString* s = cdRunning
        ? [NSString stringWithFormat:@"%02d:%02d", cdRemain / 60, cdRemain % 60]
        : (cdRemain == 0 && cdLastPet == -1 ? @"已执行" : @"开始");
    cdBtnLab2.text = s;
}


static void cfg_poll(void) {
    static int n = 0;
    if ((n++ % 10) != 0) return;
    lic_post(@"/api/cfg", @{@"device": awj_device_id(), @"product": @"wlxq"}, ^(NSDictionary* r){
        if ([r[@"petmode"] respondsToSelector:@selector(intValue)]) {
            int m = [r[@"petmode"] intValue];
            if (m >= 0 && m <= 99) g_pet_mode = m;
        }
    });
}

static void cd_tick(void) {
    cfg_poll();
    // 自动模式：进入宠物战的那一拍自动开倒计时
    if (cdAuto) {
        int pet = is_pet_battle();
        if (pet == 1 && cdLastPet == 0 && !cdRunning) {
            cdRemain = cdMinCfg * 60 + cdSecCfg;
            cdRunning = 1;
        }
        // 离开保卫宠物（回到大厅）→ 自动模式下的倒计时立即停掉
        if (pet == 0 && cdRunning) {
            cdRunning = 0;
            LOG("cd stopped: left pet battle");
        }
        cdLastPet = pet;
    } else {
        cdLastPet = 0;
    }
    if (cdRunning) {
        if (cdRemain > 0) cdRemain--;
        if (cdRemain <= 0) {
            cdRunning = 0;
            cdLastPet = -1;
            LOG("countdown done -> win");
            run_on_main(^{ do_win(); });
        }
    }
    cd_update_label();
}

static UILabel* g_cdMinLab = nil;
static UILabel* g_cdSecLab = nil;
static id g_cd_tapper = nil;

@interface AWJCdTap : NSObject
@property (nonatomic) CGFloat accMin;
@property (nonatomic) CGFloat accSec;
@end
@implementation AWJCdTap
- (void)tapMin {
    cdMinCfg = (cdMinCfg + 1) % 10;
    if (g_cdMinLab) g_cdMinLab.text = [NSString stringWithFormat:@"%02d分", cdMinCfg];
    [[NSUserDefaults standardUserDefaults] setInteger:cdMinCfg forKey:@"cd_min"];
}
- (void)tapSec {
    cdSecCfg = (cdSecCfg + 5) % 60;
    if (g_cdSecLab) g_cdSecLab.text = [NSString stringWithFormat:@"%02d秒", cdSecCfg];
    [[NSUserDefaults standardUserDefaults] setInteger:cdSecCfg forKey:@"cd_sec"];
}

// 上下滑动调整（上滑 +1）
- (void)panMin:(UIPanGestureRecognizer*)g {
    if (g.state == UIGestureRecognizerStateBegan) { self.accMin = 0; return; }
    if (g.state != UIGestureRecognizerStateChanged) return;
    self.accMin += [g translationInView:g.view].y;
    [g setTranslation:CGPointZero inView:g.view];
    while (self.accMin <= -16) {
        self.accMin += 16;
        cdMinCfg = (cdMinCfg + 1) % 10;
        if (g_cdMinLab) g_cdMinLab.text = [NSString stringWithFormat:@"%02d分", cdMinCfg];
        [[NSUserDefaults standardUserDefaults] setInteger:cdMinCfg forKey:@"cd_min"];
    }
    while (self.accMin >= 16) {
        self.accMin -= 16;
        cdMinCfg = (cdMinCfg + 9) % 10;
        if (g_cdMinLab) g_cdMinLab.text = [NSString stringWithFormat:@"%02d分", cdMinCfg];
        [[NSUserDefaults standardUserDefaults] setInteger:cdMinCfg forKey:@"cd_min"];
    }
}
- (void)panSec:(UIPanGestureRecognizer*)g {
    if (g.state == UIGestureRecognizerStateBegan) { self.accSec = 0; return; }
    if (g.state != UIGestureRecognizerStateChanged) return;
    self.accSec += [g translationInView:g.view].y;
    [g setTranslation:CGPointZero inView:g.view];
    while (self.accSec <= -12) {
        self.accSec += 12;
        cdSecCfg = (cdSecCfg + 1) % 60;
        if (g_cdSecLab) g_cdSecLab.text = [NSString stringWithFormat:@"%02d秒", cdSecCfg];
        [[NSUserDefaults standardUserDefaults] setInteger:cdSecCfg forKey:@"cd_sec"];
    }
    while (self.accSec >= 12) {
        self.accSec -= 12;
        cdSecCfg = (cdSecCfg + 59) % 60;
        if (g_cdSecLab) g_cdSecLab.text = [NSString stringWithFormat:@"%02d秒", cdSecCfg];
        [[NSUserDefaults standardUserDefaults] setInteger:cdSecCfg forKey:@"cd_sec"];
    }
}
@end

static void awj_toggle_panel(void);

@interface AWJOutsideTap : NSObject <UIGestureRecognizerDelegate>
@end
@implementation AWJOutsideTap
- (void)handleTap:(UITapGestureRecognizer*)g { awj_toggle_panel(); }   // 面板外点击 → 关闭
- (BOOL)gestureRecognizer:(UIGestureRecognizer*)g shouldReceiveTouch:(UITouch*)t {
    if (!g_awj_panel) return NO;
    CGPoint pt = [t locationInView:g_awj_panel.superview];
    return !CGRectContainsPoint(g_awj_panel.frame, pt);   // 只接面板外的点击
}
@end
static AWJOutsideTap* g_tap_delegate;

static UIScrollView* g_panel_sv = nil;

static void awj_close_ui_panel(void) {
    if (g_awj_panel) {
        NSUserDefaults* d = [NSUserDefaults standardUserDefaults];   // 记住面板位置
        [d setFloat:g_awj_panel.frame.origin.x forKey:@"awj_panel_x"];
        [d setFloat:g_awj_panel.frame.origin.y forKey:@"awj_panel_y"];
        if (g_panel_sv) [d setFloat:g_panel_sv.contentOffset.y forKey:@"awj_panel_scroll"];
        [g_awj_panel removeFromSuperview];
        g_awj_panel = nil;
        g_panel_sv = nil;
    }
    if (g_awj_tap_out) {
        [g_awj_host removeGestureRecognizer:g_awj_tap_out];
        g_awj_tap_out = nil;
    }
}

static void awj_toggle_panel(void) {
    if (!g_awj_host) return;
    ensure_resolved();
    LOG("panel open ready=%d battle=%d", g_m_kill_monster != NULL, view() != NULL);
    if (g_awj_panel) {
        awj_close_ui_panel();
        return;
    }

    CGFloat w = 300;
    int gridItems = GM_BTN_COUNT + 7;   // 自动推关 / 自动清场 / PVP判胜 / 雷神 / 洛姬 / 扩建城墙 / 增加属性 + GM 按钮
    int gridRows = (gridItems + 1) / 2;
    CGFloat footerH = 36;
    CGFloat gridH = (CGFloat)gridRows * 46.0f;
    CGFloat rowH = 40.0f;
    CGFloat attrRowH = 46.0f;
    CGFloat attrH = 6 * attrRowH;
    CGFloat contentH = gridH + 2 + rowH + attrH + attrRowH + 60;
    CGFloat sw = g_awj_host.bounds.size.width;
    CGFloat sh = g_awj_host.bounds.size.height;
    // 只露出 1 个属性行，其余靠滚动
    // 面板只显示到「加速」那一栏，其余（属性/怪物血量）靠滚动查看
    CGFloat hgt = MIN(36 + gridH + 2 + rowH + footerH + 12, sh * 0.8f);

    UIView* p = [[UIView alloc] initWithFrame:CGRectMake((sw - w) / 2, (sh - hgt) / 2, w, hgt)];
    // 恢复上次拖动后的位置
    NSUserDefaults* ud0 = [NSUserDefaults standardUserDefaults];
    if ([ud0 objectForKey:@"awj_panel_x"] != nil) {
        CGFloat px = [ud0 floatForKey:@"awj_panel_x"];
        CGFloat py = [ud0 floatForKey:@"awj_panel_y"];
        if (px >= -w * 0.5 && px <= sw - 40 && py >= 0 && py <= sh - 60) {
            CGRect f = p.frame;
            f.origin = CGPointMake(px, py);
            p.frame = f;
        }
    }
    p.backgroundColor = [UIColor colorWithRed:14/255.0 green:27/255.0 blue:46/255.0 alpha:0.94];
    p.layer.cornerRadius = 14;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [UIColor colorWithRed:90/255.0 green:150/255.0 blue:220/255.0 alpha:0.5].CGColor;

    UIView* bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 36)];
    [p addSubview:bar];
    awj_make_draggable(bar, p);

    UILabel* title = [[UILabel alloc] initWithFrame:CGRectMake(0, 6, w, 24)];
    title.text = @"小逸";
    title.textAlignment = NSTextAlignmentCenter;
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:17];
    [bar addSubview:title];

    UIButton* xBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    xBtn.frame = CGRectMake(w - 38, 3, 32, 30);
    [xBtn setTitle:@"×" forState:UIControlStateNormal];
    [xBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1] forState:UIControlStateNormal];
    xBtn.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightLight];
    [xBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){ awj_toggle_panel(); }]
        forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:xBtn];

    CGFloat listH = hgt - 36 - footerH;
    UIScrollView* sv = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 36, w, listH)];
    sv.showsVerticalScrollIndicator = YES;
    sv.contentSize = CGSizeMake(w, contentH);
    [p addSubview:sv];
    g_panel_sv = sv;
    {
        NSUserDefaults* uds = [NSUserDefaults standardUserDefaults];   // 恢复上次滚动位置
        if ([uds objectForKey:@"awj_panel_scroll"] != nil) {
            CGFloat y = [uds floatForKey:@"awj_panel_scroll"];
            if (y > 0 && y < contentH) [sv setContentOffset:CGPointMake(0, y) animated:NO];
        }
    }

    __block int gr = 0, gc = 0;
    CGFloat bw = (w - 28) / 2.0f;
    void (^place)(UIButton*) = ^(UIButton* b){
        b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.75;
        b.frame = CGRectMake(10 + gc * (bw + 8), 6 + gr * 46, bw, 40);
        gc++;
        if (gc == 2) { gc = 0; gr++; }
        [sv addSubview:b];
    };

    UIButton* winBtn = awj_btn(@"PVP直接胜利", awj_off_color(), ^{
        ensure_resolved();
        LOG("tap: win");
        run_on_main(^{ do_win(); });
    });
    winBtn.backgroundColor = awj_off_color();
    place(winBtn);
    [winBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ awj_flash(winBtn); });
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* autoBtn = awj_btn(@"自动清场", awj_off_color(), ^{});
    autoBtn.backgroundColor = g_auto ? awj_on_color() : awj_off_color();
    place(autoBtn);
    [autoBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        g_auto = !g_auto;
        autoBtn.backgroundColor = g_auto ? awj_on_color() : awj_off_color();
        LOG("auto=%d", g_auto);
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* pushBtn = awj_btn(@"自动推关", awj_off_color(), ^{});
    pushBtn.backgroundColor = g_push ? awj_on_color() : awj_off_color();
    place(pushBtn);
    [pushBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        g_push = !g_push;
        pushBtn.backgroundColor = g_push ? awj_on_color() : awj_off_color();
        ensure_hid();
        LOG("push=%d tap=%d enq=%d", g_push, g_create_finger != NULL,
            [UIApplication.sharedApplication respondsToSelector:@selector(_enqueueHIDEvent:)]);
        if (g_push && g_awj_panel) {       // 开推关就收起面板，否则点击全被面板吃掉
            LOG("push: close panel");
            awj_toggle_panel();
        }
    }] forControlEvents:UIControlEventTouchUpInside];

    volatile int* tflags[2] = { &g_t_sp, &g_t_inv };

    for (int i = 0; i < GM_BTN_COUNT; i++) {
        int idx = i;
        volatile int* flag = (i < 2) ? tflags[i] : NULL;
        UIButton* b = awj_btn([NSString stringWithUTF8String:kGmBtns[i].title], awj_off_color(), ^{});
        b.backgroundColor = (flag && *flag) ? awj_on_color() : awj_off_color();
        place(b);

        if (flag) {
            [b addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
                *flag = *flag ? 0 : 1;
                b.backgroundColor = (*flag) ? awj_on_color() : awj_off_color();
                LOG("toggle %s -> %d", kGmBtns[idx].method, *flag);
                if (*flag) run_on_main(^{ gm_call(idx); });
            }] forControlEvents:UIControlEventTouchUpInside];
        } else {
            [b addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
                LOG("tap: %s", kGmBtns[idx].method);
                run_on_main(^{ gm_call(idx); });
            }] forControlEvents:UIControlEventTouchUpInside];
            [b addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ awj_flash(b); });
            }] forControlEvents:UIControlEventTouchUpInside];
        }
    }

    UIButton* lokiBtn = awj_btn(@"召唤洛姬", awj_off_color(), ^{
        ensure_resolved();
        LOG("tap: loki");
        run_on_main(^{ do_summon_hero("洛姬 4"); });
    });
    lokiBtn.backgroundColor = awj_off_color();
    place(lokiBtn);
    [lokiBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ awj_flash(lokiBtn); });
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* thorBtn = awj_btn(@"召唤白蛇", awj_off_color(), ^{
        ensure_resolved();
        LOG("tap: thor");
        run_on_main(^{ do_summon_hero("白蛇 4"); });
    });
    thorBtn.backgroundColor = awj_off_color();
    place(thorBtn);
    [thorBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ awj_flash(thorBtn); });
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* gridBtn = awj_btn(@"扩建一次", awj_off_color(), ^{
        ensure_resolved();
        LOG("tap: grid");
        run_on_main(^{ do_unlock_grid(); });
    });
    gridBtn.backgroundColor = awj_off_color();
    place(gridBtn);
    [gridBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ awj_flash(gridBtn); });
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* attrBtn = awj_btn(@"应用属性", awj_off_color(), ^{
        ensure_resolved();
        LOG("tap: apply all attrs");
        NSArray* names = @[@"暴击", @"爆伤", @"伤害加成", @"最终攻击力千分比", @"物理攻击", @"攻速"];
        NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
        int idx = 0;
        for (NSString* n in names) {
            float v = [d floatForKey:[NSString stringWithFormat:@"awj_attr_%@", n]];
            int iv = (int)(roundf(v)) * 1000;
            if (iv <= 0) continue;
            NSString* c = [NSString stringWithFormat:@"修改英雄属性 %@ %d", n, iv];
            LOG("cmd attr %@ %d", n, iv);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(idx * 0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ exec_cmd([c UTF8String]); });
            idx++;
        }
        LOG("attrs queued: %d", idx);
    });
    attrBtn.backgroundColor = awj_off_color();
    place(attrBtn);
    [attrBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ awj_flash(attrBtn); });
    }] forControlEvents:UIControlEventTouchUpInside];

    // ---- 命令输入行 ----
    CGFloat extraY = 6 + gridH + 2;

    // 全局加速滑条（Unity Time.timeScale，1-20x）
    UIView* spdBox = [[UIView alloc] initWithFrame:CGRectMake(6, extraY + 2, w - 12, 38)];
    spdBox.backgroundColor = [UIColor colorWithRed:0.08 green:0.13 blue:0.21 alpha:0.9];
    spdBox.layer.cornerRadius = 8;
    spdBox.layer.borderWidth = 1;
    spdBox.layer.borderColor = [UIColor colorWithRed:0.24 green:0.35 blue:0.52 alpha:1].CGColor;
    [sv addSubview:spdBox];

    UILabel* spdLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, extraY + 8, 150, 24)];
    spdLabel.text = @"加速（主线推荐3倍）: 1x";
    spdLabel.textColor = [UIColor colorWithWhite:0.9 alpha:1];
    spdLabel.font = [UIFont boldSystemFontOfSize:12];
    spdLabel.adjustsFontSizeToFitWidth = YES;
    spdLabel.minimumScaleFactor = 0.65;
    [sv addSubview:spdLabel];

    UISlider* spdSlider = [[UISlider alloc] initWithFrame:CGRectMake(166, extraY + 11, w - 176, 18)];
    spdSlider.minimumValue = 1.0f;
    spdSlider.maximumValue = 10.0f;
    float savedSpd = [[NSUserDefaults standardUserDefaults] floatForKey:@"awj_tspeed"];
    if (savedSpd < 1.0f || savedSpd > 10.0f) savedSpd = 1.0f;
    spdSlider.value = roundf(savedSpd);
    spdLabel.text = [NSString stringWithFormat:@"加速（主线推荐3倍）: %.0fx", spdSlider.value];
    spdSlider.minimumTrackTintColor = [UIColor colorWithRed:0.15 green:0.6 blue:0.5 alpha:1];
    [spdSlider setThumbImage:awj_thumb() forState:UIControlStateNormal];
    [spdSlider setThumbImage:awj_thumb() forState:UIControlStateHighlighted];
    [spdSlider addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        float v = roundf(spdSlider.value);
        if (v < 1) v = 1;
        if (v > 10) v = 10;
        spdSlider.value = v;
        spdLabel.text = [NSString stringWithFormat:@"加速（主线推荐3倍）: %.0fx", v];
        [[NSUserDefaults standardUserDefaults] setFloat:v forKey:@"awj_tspeed"];
        g_spd_saved = v;
        run_on_main(^{ do_set_speed(v); });   // 战斗加速（1-20x）
    }] forControlEvents:UIControlEventValueChanged];
    [sv addSubview:spdSlider];


    NSArray* attrs = @[@"暴击", @"爆伤", @"伤害加成", @"最终攻击力千分比",
                       @"物理攻击", @"攻速"];

    for (int a = 0; a < (int)attrs.count; a++) {
        NSString* name = attrs[a];
        CGFloat ry = extraY + rowH + 6 + a * attrRowH;

        UIView* attrBox = [[UIView alloc] initWithFrame:CGRectMake(6, ry + 1, w - 12, 42)];
        attrBox.backgroundColor = [UIColor colorWithRed:0.08 green:0.13 blue:0.21 alpha:0.9];
        attrBox.layer.cornerRadius = 8;
        attrBox.layer.borderWidth = 1;
        attrBox.layer.borderColor = [UIColor colorWithRed:0.24 green:0.35 blue:0.52 alpha:1].CGColor;
        [sv addSubview:attrBox];

        UILabel* nameLab = [[UILabel alloc] initWithFrame:CGRectMake(10, ry + 2, 170, 18)];
        nameLab.text = name;
        nameLab.textColor = [UIColor colorWithWhite:0.9 alpha:1];
        nameLab.font = [UIFont boldSystemFontOfSize:12];
        nameLab.adjustsFontSizeToFitWidth = YES;
        nameLab.minimumScaleFactor = 0.65;
        [sv addSubview:nameLab];

        UILabel* valLab = [[UILabel alloc] initWithFrame:CGRectMake(w - 92, ry + 2, 72, 18)];
        valLab.text = @"0";
        valLab.textColor = [UIColor colorWithWhite:0.85 alpha:1];
        valLab.font = [UIFont systemFontOfSize:12];
        valLab.textAlignment = NSTextAlignmentRight;
        [sv addSubview:valLab];

        UISlider* sl = [[UISlider alloc] initWithFrame:CGRectMake(10, ry + 22, w - 20, 18)];
        sl.minimumValue = 0;
        sl.maximumValue = 1000;
        sl.minimumTrackTintColor = [UIColor colorWithRed:0.15 green:0.6 blue:0.5 alpha:1];
        [sl setThumbImage:awj_thumb() forState:UIControlStateNormal];
        [sl setThumbImage:awj_thumb() forState:UIControlStateHighlighted];

        NSString* keepKey = [NSString stringWithFormat:@"awj_attr_%@", name];
        NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
        float savedVal = [ud floatForKey:keepKey];
        if (savedVal > 0 && savedVal <= 1000) {
            sl.value = roundf(savedVal);
            valLab.text = [NSString stringWithFormat:@"%d", (int)(roundf(savedVal)) * 1000];
        } else {
            sl.value = 0;
            valLab.text = @"0";
        }

        [sl addAction:[UIAction actionWithHandler:^(__kindof UIAction* a2){
            int v = (int)(roundf(sl.value)) * 1000;
            sl.value = v / 1000;
            valLab.text = [NSString stringWithFormat:@"%d", v];
            [[NSUserDefaults standardUserDefaults] setFloat:sl.value forKey:keepKey];
        }] forControlEvents:UIControlEventValueChanged];
        [sl addAction:[UIAction actionWithHandler:^(__kindof UIAction* a2){
            int v = (int)(roundf(sl.value)) * 1000;
            if (v <= 0) return;
            NSString* c = [NSString stringWithFormat:@"修改英雄属性 %@ %d", name, v];
            LOG("cmd attr %@ %d", name, v);
            run_on_main(^{ exec_cmd([c UTF8String]); });
        }] forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
        [sv addSubview:sl];
    }

    // 怪物血量滑条（放到最下面）
    CGFloat hy = extraY + rowH + attrH + 12;
    UIView* hpBox = [[UIView alloc] initWithFrame:CGRectMake(6, hy + 1, w - 12, 42)];
    hpBox.backgroundColor = [UIColor colorWithRed:0.08 green:0.13 blue:0.21 alpha:0.9];
    hpBox.layer.cornerRadius = 8;
    hpBox.layer.borderWidth = 1;
    hpBox.layer.borderColor = [UIColor colorWithRed:0.24 green:0.35 blue:0.52 alpha:1].CGColor;
    [sv addSubview:hpBox];

    UILabel* hpLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, hy + 2, 200, 18)];
    hpLabel.text = @"怪物血量: 100%";
    hpLabel.textColor = [UIColor colorWithWhite:0.9 alpha:1];
    hpLabel.font = [UIFont boldSystemFontOfSize:12];
    hpLabel.adjustsFontSizeToFitWidth = YES;
    hpLabel.minimumScaleFactor = 0.7;
    [sv addSubview:hpLabel];

    UISlider* hpSlider = [[UISlider alloc] initWithFrame:CGRectMake(10, hy + 22, w - 20, 18)];
    hpSlider.minimumValue = 1;
    hpSlider.maximumValue = 100;
    hpSlider.value = 100;
    hpSlider.minimumTrackTintColor = [UIColor colorWithRed:0.75 green:0.45 blue:0.15 alpha:1];
    [hpSlider setThumbImage:awj_thumb() forState:UIControlStateNormal];
    [hpSlider setThumbImage:awj_thumb() forState:UIControlStateHighlighted];
    [hpSlider addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        int pct = (int)roundf(hpSlider.value);
        hpSlider.value = pct;
        hpLabel.text = [NSString stringWithFormat:@"怪物血量: %d%%", pct];
    }] forControlEvents:UIControlEventValueChanged];
    [hpSlider addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        int pct = (int)roundf(hpSlider.value);
        NSString* c = [NSString stringWithFormat:@"设置怪物血量百分比 %d", pct];
        LOG("cmd hp %d", pct);
        run_on_main(^{ exec_cmd([c UTF8String]); });
    }] forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [sv addSubview:hpSlider];

    // ---- 宠物倒计时行：分/秒 + 自动 + 开始 ----
    CGFloat cdY = hy + 46;
    UIView* cdBox = [[UIView alloc] initWithFrame:CGRectMake(6, cdY, w - 12, 42)];
    cdBox.backgroundColor = [UIColor colorWithRed:0.08 green:0.13 blue:0.21 alpha:0.9];
    cdBox.layer.cornerRadius = 8;
    cdBox.layer.borderWidth = 1;
    cdBox.layer.borderColor = [UIColor colorWithRed:0.24 green:0.35 blue:0.52 alpha:1].CGColor;
    [sv addSubview:cdBox];
    UILabel* cdMinLab = [[UILabel alloc] initWithFrame:CGRectMake(10, cdY + 6, 50, 30)];
    cdMinLab.text = [NSString stringWithFormat:@"%02d分", cdMinCfg];
    cdMinLab.textColor = UIColor.whiteColor;
    cdMinLab.font = [UIFont boldSystemFontOfSize:13];
    cdMinLab.textAlignment = NSTextAlignmentCenter;
    cdMinLab.backgroundColor = [UIColor colorWithRed:0.13 green:0.21 blue:0.33 alpha:1];
    cdMinLab.layer.cornerRadius = 6;
    cdMinLab.layer.masksToBounds = YES;
    cdMinLab.layer.borderWidth = 1;
    cdMinLab.layer.borderColor = [UIColor colorWithRed:0.43 green:0.56 blue:0.75 alpha:1].CGColor;
    cdMinLab.userInteractionEnabled = YES;
    [sv addSubview:cdMinLab];

    UILabel* cdSecLab = [[UILabel alloc] initWithFrame:CGRectMake(64, cdY + 6, 50, 30)];
    cdSecLab.text = [NSString stringWithFormat:@"%02d秒", cdSecCfg];
    cdSecLab.textColor = UIColor.whiteColor;
    cdSecLab.font = [UIFont boldSystemFontOfSize:13];
    cdSecLab.textAlignment = NSTextAlignmentCenter;
    cdSecLab.backgroundColor = [UIColor colorWithRed:0.13 green:0.21 blue:0.33 alpha:1];
    cdSecLab.layer.cornerRadius = 6;
    cdSecLab.layer.masksToBounds = YES;
    cdSecLab.layer.borderWidth = 1;
    cdSecLab.layer.borderColor = [UIColor colorWithRed:0.43 green:0.56 blue:0.75 alpha:1].CGColor;
    cdSecLab.userInteractionEnabled = YES;
    [sv addSubview:cdSecLab];

    UILabel* cdVert = [[UILabel alloc] initWithFrame:CGRectMake(118, cdY + 12, 46, 18)];
    cdVert.text = @"宠物专用";
    cdVert.numberOfLines = 1;
    cdVert.textColor = UIColor.whiteColor;
    cdVert.font = [UIFont systemFontOfSize:10];
    cdVert.adjustsFontSizeToFitWidth = YES;
    cdVert.minimumScaleFactor = 0.7;
    cdVert.textAlignment = NSTextAlignmentCenter;
    [sv addSubview:cdVert];

    UIButton* cdAutoBtn = awj_btn(cdAuto ? @"自动开" : @"自动",
                                  cdAuto ? awj_on_color() : awj_off_color(), ^{});
    cdAutoBtn.frame = CGRectMake(w - 132, cdY + 6, 58, 30);
    cdAutoBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [sv addSubview:cdAutoBtn];
    [cdAutoBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        cdAuto = cdAuto ? 0 : 1;
        cdAutoBtn.backgroundColor = cdAuto ? awj_on_color() : awj_off_color();
        [cdAutoBtn setTitle:(cdAuto ? @"自动开" : @"自动") forState:UIControlStateNormal];
        LOG("cd auto=%d", cdAuto);
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton* cdStartBtn = awj_btn(@"开始", awj_off_color(), ^{});
    cdStartBtn.frame = CGRectMake(w - 68, cdY + 6, 58, 30);   // 右边距与左侧「分」一致
    cdStartBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [sv addSubview:cdStartBtn];
    {
        cdBtnLab2 = [[UILabel alloc] initWithFrame:cdStartBtn.bounds];
        cdBtnLab2.text = @"开始";
        cdBtnLab2.textColor = UIColor.whiteColor;
        cdBtnLab2.font = [UIFont boldSystemFontOfSize:13];
        cdBtnLab2.textAlignment = NSTextAlignmentCenter;
        cdBtnLab2.userInteractionEnabled = NO;
        [cdStartBtn addSubview:cdBtnLab2];
        [cdStartBtn setTitle:@"" forState:UIControlStateNormal];
    }
    [cdStartBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        if (cdRunning) {                     // 运行中再点 = 取消
            cdRunning = 0;
            cd_update_label();
            LOG("cd cancelled");
            return;
        }
        [[NSUserDefaults standardUserDefaults] setInteger:cdMinCfg forKey:@"cd_min"];
        [[NSUserDefaults standardUserDefaults] setInteger:cdSecCfg forKey:@"cd_sec"];
        cdRemain = cdMinCfg * 60 + cdSecCfg;
        cdRunning = 1;
        cd_update_label();
        LOG("cd start %d", cdRemain);
    }] forControlEvents:UIControlEventTouchUpInside];

    // 点分/秒数字调整（分 +1，秒 +5）
    g_cdMinLab = cdMinLab;
    g_cdSecLab = cdSecLab;
    if (!g_cd_tapper) g_cd_tapper = [AWJCdTap new];
    [cdMinLab addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:g_cd_tapper
                                                                        action:@selector(tapMin)]];
    [cdSecLab addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:g_cd_tapper
                                                                        action:@selector(tapSec)]];
    // 上下滑动调整；按住分/秒框时优先给它，不被面板滚动抢走
    UIPanGestureRecognizer* panMin = [[UIPanGestureRecognizer alloc] initWithTarget:g_cd_tapper
                                                                            action:@selector(panMin:)];
    UIPanGestureRecognizer* panSec = [[UIPanGestureRecognizer alloc] initWithTarget:g_cd_tapper
                                                                            action:@selector(panSec:)];
    [cdMinLab addGestureRecognizer:panMin];
    [cdSecLab addGestureRecognizer:panSec];
    [sv.panGestureRecognizer requireGestureRecognizerToFail:panMin];
    [sv.panGestureRecognizer requireGestureRecognizerToFail:panSec];
    cd_update_label();


    // ---- 卡密区域（预留） ----
    UIView* footer = [[UIView alloc] initWithFrame:CGRectMake(0, hgt - footerH, w, footerH)];
    footer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.22];
    [p addSubview:footer];

    UIButton* licBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    licBtn.frame = CGRectMake(8, 8, w - 162, 20);   // 留出中间提示 + 右侧解绑的空间
    licBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    licBtn.titleLabel.font = [UIFont systemFontOfSize:9];
    licBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    licBtn.titleLabel.minimumScaleFactor = 0.7;
    licBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [licBtn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1] forState:UIControlStateNormal];
    if (g_lic_ok) {
        [licBtn setTitle:[NSString stringWithFormat:@"卡密到期: %@", g_lic_exp ?: @""]
                forState:UIControlStateNormal];
    } else {
        [licBtn setTitle:@"未激活，点此输入卡密" forState:UIControlStateNormal];
    }
    [footer addSubview:licBtn];

    __weak UIButton* weakLic = licBtn;
    [licBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        if (g_lic_ok) return;
        lic_activate_dialog(g_awj_host.rootViewController, ^(BOOL ok, NSString* msg){
            if (ok) {
                [weakLic setTitle:[NSString stringWithFormat:@"卡密到期: %@", g_lic_exp ?: @""]
                         forState:UIControlStateNormal];
            } else {
                LOG("activation failed: %s", msg.UTF8String);
            }
        });
    }] forControlEvents:UIControlEventTouchUpInside];

    // 中间提示：字号很小，只在剩余空间显示，不挤压卡密到期时间
    UILabel* keyHint = [[UILabel alloc] initWithFrame:CGRectMake(w - 152, 10, 62, 16)];
    keyHint.text = @"音量键隐藏面板";
    keyHint.textColor = UIColor.whiteColor;   // 与解绑按钮文字同色
    keyHint.font = [UIFont systemFontOfSize:7];
    keyHint.textAlignment = NSTextAlignmentCenter;
    keyHint.adjustsFontSizeToFitWidth = YES;
    keyHint.minimumScaleFactor = 0.7;
    keyHint.lineBreakMode = NSLineBreakByTruncatingTail;
    [footer addSubview:keyHint];

    NSString* unbindTitle = g_unbind_left >= 0
        ? [NSString stringWithFormat:@"解绑(%d)", g_unbind_left]
        : @"解绑";
    UIButton* unbindBtn = awj_btn(unbindTitle, awj_off_color(), ^{});
    unbindBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    unbindBtn.layer.cornerRadius = 6;
    unbindBtn.frame = CGRectMake(w - 86, 6, 74, 24);
    [footer addSubview:unbindBtn];

    [unbindBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
        NSString* tok = [d stringForKey:@"awj_license_key"];
        if (tok.length == 0) return;
        lic_post(@"/api/unbind", @{@"token": tok, @"product": @"wlxq"}, ^(NSDictionary* r){
            if ([r[@"ok"] boolValue]) {
                [d removeObjectForKey:@"awj_license_key"];
                [d removeObjectForKey:@"awj_license_expire"];
                g_lic_ok = 0;
                g_lic_exp = nil;
                if (r[@"unbind_left"]) {
                    g_unbind_left = [r[@"unbind_left"] intValue];
                    [unbindBtn setTitle:[NSString stringWithFormat:@"解绑(%d)", g_unbind_left]
                               forState:UIControlStateNormal];
                }
                [weakLic setTitle:@"未激活，点此输入卡密" forState:UIControlStateNormal];
                LOG("license unbound");
            } else {
                LOG("unbind failed: %s", [r[@"msg"] ?: @"?" UTF8String]);
            }
        });
    }] forControlEvents:UIControlEventTouchUpInside];

    [g_awj_host addSubview:p];
    g_awj_panel = p;

    // 面板外点击 → 关闭（手势判位置，不加透明遮罩）
    if (!g_tap_delegate) g_tap_delegate = [AWJOutsideTap new];
    if (!g_awj_tap_out) {
        g_awj_tap_out = [[UITapGestureRecognizer alloc] initWithTarget:g_tap_delegate
                                                               action:@selector(handleTap:)];
        g_awj_tap_out.cancelsTouchesInView = NO;
        g_awj_tap_out.delegate = g_tap_delegate;
        [g_awj_host addGestureRecognizer:g_awj_tap_out];
    }
}

static void awj_build_ui(void) {
    if (g_awj_ball) return;
    UIWindowScene* sc = awj_scene();
    if (!sc) return;

    UIWindow* host = nil;
    for (UIWindow* w in sc.windows) {
        if (w.isKeyWindow) { host = w; break; }
    }
    if (!host) host = sc.windows.firstObject;
    if (!host) return;
    g_awj_host = host;

    CGFloat sw = host.bounds.size.width;
    UIButton* ball = [UIButton buttonWithType:UIButtonTypeSystem];
    ball.frame = CGRectMake(sw - 60, 240, 44, 44);
    ball.backgroundColor = [UIColor colorWithRed:0.1 green:0.55 blue:1 alpha:0.9];
    [ball setTitle:@"逸" forState:UIControlStateNormal];
    [ball setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    ball.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    ball.layer.cornerRadius = 22;
    ball.layer.borderWidth = 1.5;
    ball.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
    [ball addAction:[UIAction actionWithHandler:^(__kindof UIAction* a){
        if (!g_lic_ok) {
            UIViewController* vc = g_awj_host.rootViewController;
            if (g_lock_msg.length > 0 && vc) {
                UIAlertController* ac = [UIAlertController alertControllerWithTitle:@"提示"
                                                                           message:g_lock_msg
                                                                    preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                [ac addAction:[UIAlertAction actionWithTitle:@"输入卡密" style:UIAlertActionStyleDefault handler:^(UIAlertAction* a){
                    lic_activate_dialog(vc, ^(BOOL ok, NSString* msg){
                        if (ok) awj_toggle_panel();
                    });
                }]];
                [vc presentViewController:ac animated:YES completion:nil];
                return;
            }
            lic_activate_dialog(vc, ^(BOOL ok, NSString* msg){
                if (ok) awj_toggle_panel();
                else LOG("activation failed: %s", msg.UTF8String);
            });
            return;
        }
        awj_toggle_panel();
    }] forControlEvents:UIControlEventTouchUpInside];
    [host addSubview:ball];
    awj_make_draggable(ball, ball);
    g_awj_ball = ball;

    LOG("ui built on game window");
}

__attribute__((constructor))
static void awj_init(void) {
    const char* home = getenv("HOME");
    LOG("loaded pid=%d home=%s", getpid(), home ? home : "?");
    float spd0 = [[NSUserDefaults standardUserDefaults] floatForKey:@"awj_tspeed"];
    if (spd0 >= 1.0f && spd0 <= 10.0f) g_spd_saved = spd0;
    awj_watch_volume();
    {
        NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
        int m = (int)[d integerForKey:@"cd_min"];
        int s = (int)[d integerForKey:@"cd_sec"];
        cdMinCfg = (m >= 0 && m <= 9) ? m : 3;
        cdSecCfg = (s >= 0 && s <= 59) ? s : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* t){ cd_tick(); }];
            LOG("countdown timer started (%02d:%02d)", cdMinCfg, cdSecCfg);
        });
    }
    lic_check();
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        usleep(12 * 1000000);
        for (;;) {
            lic_heartbeat();
            usleep(300 * 1000000);
        }
    });
    pthread_t t;
    pthread_create(&t, NULL, auto_thread, NULL);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        usleep(10 * 1000000);   // 启动后 10 秒出球（对齐安卓）
        for (int i = 0; i < 600 && !g_awj_ball; i++) {
            dispatch_async(dispatch_get_main_queue(), ^{ awj_build_ui(); });
            usleep(500000);
        }
    });
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        usleep(10 * 1000000);   // 等 Unity 运行时初始化稳定
        for (int i = 0; i < 600; i++) {          // 最多等 5 分钟
            if (!unity_loaded()) { usleep(500000); continue; }
            if (!x_domain_get && !resolve_api()) { usleep(500000); continue; }
            if (x_domain_get() && resolve_game()) break;
            usleep(500000);
        }
        if (!g_m_kill_monster) LOG("init incomplete (will retry on command)");
        else LOG("ready");
    });
}

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <unistd.h>

// 合并 CCSwitchData（切 SIM）与 CCCellularRate（切 5G/4G）：
//  - 在 Data 菜单内联复用 Rate 原生 5G/4G 菜单项（原生 handler + 勾选态）；
//  - 设置页隐藏 Rate 模块行；
//  - 拦截 Data 主动退出整个 CC 面板，仅保留框架自身的菜单收起/手势收起。

static NSString *const kRateIdentPrefix = @"cc_merge_rate_";
static NSString *const kRateModuleIdent = @"netskao.cccellularratemodule";
static NSString *const kDiagVersion = @"diag12";

static id gDataCtl = nil, gDataCvc = nil, gDataModule = nil;
static id gRateCtl = nil, gRateCvc = nil, gRateModule = nil;
static id gManager = nil;

static IMP origSetMenuItems = NULL;
static BOOL gHooked = NO, gCtlHooked = NO;

static void cc_appendRateItems(id self);
static void cc_tryHook(void);
static void cc_installCtlHooks(void);
static void cc_installSettingsHooks(void);
static void cc_installSBHooks(void);
static void cc_diagCollect(void);
static void cc_diagWrite(NSString *line);

#pragma mark - 工具

static id ivarObj(id obj, const char *name) {
    @try {
        if (!obj) return nil;
        Ivar iv = class_getInstanceVariable([obj class], name);
        if (!iv) return nil;
        const char *type = ivar_getTypeEncoding(iv);
        if (!type || type[0] != '@') return nil;
        return object_getIvar(obj, iv);
    } @catch (__unused NSException *e) { return nil; }
}

static NSString *cls(id o) { return o ? NSStringFromClass([o class]) : @"(nil)"; }
static BOOL hitRate(NSString *s) { return s && [[s lowercaseString] containsString:@"cellularrate"]; }
static BOOL hitData(NSString *s)  { return s && [[s lowercaseString] containsString:@"switchdata"]; }

// Data 类判定按类名缓存：纯布尔结果缓存，不读实例变量，避免菜单重建高频重复父类链匹配
static NSMutableDictionary *sDataClassCache = nil;

static BOOL cc_isDataInstance(id self) {
    @try {
        Class c = [self class];
        NSString *cn = NSStringFromClass(c);
        if (!sDataClassCache) sDataClassCache = [[NSMutableDictionary alloc] init];
        NSNumber *cached = sDataClassCache[cn];
        if (cached) return cached.boolValue;
        BOOL ok = NO;
        while (c) {
            if (hitData(NSStringFromClass(c))) { ok = YES; break; }
            c = class_getSuperclass(c);
        }
        sDataClassCache[cn] = @(ok);
        return ok;
    } @catch (__unused NSException *e) {}
    return NO;
}

static int cc_resolve(UIView *v) {
    @try {
        id r = [v nextResponder];
        while (r) {
            if ([r isKindOfClass:[UIViewController class]]) {
                id module = ivarObj(r, "_contentModule");
                id cvc    = ivarObj(r, "_contentViewController");
                NSString *ident = ivarObj(r, "_moduleIdentifier");
                NSString *mc = cls(module);
                if (hitData(mc) || hitData(ident)) { gDataCtl = r; gDataCvc = cvc; gDataModule = module; return 1; }
                if (hitRate(mc) || hitRate(ident)) { gRateCtl = r; gRateCvc = cvc; gRateModule = module; return 2; }
            }
            r = [r nextResponder];
        }
    } @catch (__unused NSException *e) {}
    return 0;
}

static void cc_walk(UIView *v) {
    @try {
        cc_resolve(v);
        for (UIView *s in v.subviews) cc_walk(s);
    } @catch (__unused NSException *e) {}
}

static id cc_findManagerInVC(UIViewController *vc) {
    @try {
        if (!vc) return nil;
        id m = ivarObj(vc, "_moduleManager");
        if (m) return m;
        for (UIViewController *ch in vc.childViewControllers) {
            id mm = cc_findManagerInVC(ch);
            if (mm) return mm;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static id cc_findManager(void) {
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            id m = cc_findManagerInVC(w.rootViewController);
            if (m) return m;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 路线 A：未启用状态下主动让框架加载 Rate 模块实例，供 Data 菜单复用原生 5G/4G 项
static void cc_ensureRateInstance(void) {
    @try {
        if (gRateCvc) return;
        if (!gManager) gManager = cc_findManager();
        if (!gManager) return;
        id inst = nil;
        if ([gManager respondsToSelector:@selector(instanceForModuleIdentifier:)])
            inst = [gManager performSelector:@selector(instanceForModuleIdentifier:) withObject:kRateModuleIdent];
        if (!inst) {
            if ([gManager respondsToSelector:@selector(loadModuleWithBundleIdentifier:)])
                [gManager performSelector:@selector(loadModuleWithBundleIdentifier:) withObject:kRateModuleIdent];
            return; // 异步加载，后续事件触发时再取 instance
        }
        gRateModule = ivarObj(inst, "_module");
        if ([gRateModule respondsToSelector:@selector(contentViewController)])
            gRateCvc = [gRateModule performSelector:@selector(contentViewController)];
        if (gDataCvc) cc_appendRateItems(gDataCvc);
    } @catch (__unused NSException *e) {}
}

// 隐藏 Rate 模块面板按钮视图（保留控制器实例，合并菜单仍可复用其原生 5G/4G 项）
static void cc_hideRate(void) {
    @try {
        if (!gRateCtl) return;
        if (![gRateCtl isKindOfClass:[UIViewController class]]) return;
        UIView *v = [(UIViewController *)gRateCtl view];
        if (v && !v.hidden) v.hidden = YES;
    } @catch (__unused NSException *e) {}
}

static void cc_scan(void) {
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) cc_walk(w);
        cc_ensureRateInstance();
        cc_hideRate();
    } @catch (__unused NSException *e) {}
}

// 事件回调（layoutSubviews）可能高频，0.5s 内只真正全扫一次；挂载解析本身幂等。
static NSTimeInterval gLastScan = 0;
static void cc_scanThrottled(void) {
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (gLastScan != 0 && now - gLastScan < 0.5) return;
    gLastScan = now;
    cc_scan();
}

static void cc_installAll(void) {
    cc_tryHook();
    cc_installCtlHooks();
    cc_installSettingsHooks();
    cc_installSBHooks();
}

#pragma mark - Rate 原生菜单项

static NSArray *cc_rateMenuItems(void) {
    @try {
        if (!gRateCvc) return nil;
        Ivar iv = class_getInstanceVariable([gRateCvc class], "_menuItems");
        if (iv) {
            id cur = object_getIvar(gRateCvc, iv);
            if ([cur isKindOfClass:[NSArray class]] && [(NSArray *)cur count] > 0) return cur;
        }
        if ([gRateCvc respondsToSelector:@selector(updatedMenuItems)]) {
            id built = [gRateCvc performSelector:@selector(updatedMenuItems)];
            if ([built isKindOfClass:[NSArray class]] && [(NSArray *)built count] > 0) return built;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static id cc_makeHeaderItem(void) {
    @try {
        Class itemCls = objc_getClass("CCUIMenuModuleItem");
        if (!itemCls) return nil;
        id alloced = ((id (*)(id, SEL))objc_msgSend)(itemCls, @selector(alloc));
        return ((id (*)(id, SEL, id, id, void (^)(void)))objc_msgSend)(
            alloced, @selector(initWithTitle:identifier:handler:),
            @"5G/4G 切换", @"cc_merge_header", nil);
    } @catch (__unused NSException *e) { return nil; }
}

#pragma mark - 唤起原生弹层（兜底）

static void cc_openNative(id cvc) {
    @try {
        if (!cvc) return;
        if (![cvc respondsToSelector:@selector(buttonTapped:forEvent:)]) return;
        [cvc performSelector:@selector(buttonTapped:forEvent:) withObject:nil withObject:nil];
    } @catch (__unused NSException *e) {}
}

#pragma mark - 菜单注入

static void cc_appendRateItems(id self) {
    @try {
        Ivar itemsIvar = class_getInstanceVariable([self class], "_menuItems");
        if (!itemsIvar) return;
        id cur = object_getIvar(self, itemsIvar);
        if (!cur || ![cur isKindOfClass:[NSArray class]]) return;
        // 框架重建菜单的空帧（incoming=0）不注入，避免 SIM 项被冲掉
        if ([(NSArray *)cur count] == 0) return;

        NSMutableArray *mut = [NSMutableArray arrayWithArray:(NSArray *)cur];

        // 分组标题分隔项（SIM 组与速率组之间），去重
        BOOL headerDup = NO;
        for (id it in mut) {
            if ([ivarObj(it, "_identifier") isEqualToString:@"cc_merge_header"]) { headerDup = YES; break; }
        }
        if (!headerDup) {
            id hdr = cc_makeHeaderItem();
            if (hdr) [mut addObject:hdr];
        }

        NSArray *rateItems = cc_rateMenuItems();
        if (rateItems && rateItems.count > 0) {
            // 复用 Rate 原生菜单项（含原生 handler 与勾选态）
            for (id ri in rateItems) {
                id ident = ivarObj(ri, "_identifier");
                BOOL dup = NO;
                for (id it in mut) {
                    if ([ivarObj(it, "_identifier") isEqual:ident]) { dup = YES; break; }
                }
                if (!dup) [mut addObject:ri];
            }
            if (origSetMenuItems) ((void (*)(id, SEL, id))origSetMenuItems)(self, @selector(setMenuItems:), mut);
        } else {
            // 兜底：Rate 原生项取不到，保留单一入口项唤起 Rate
            Class itemCls = objc_getClass("CCUIMenuModuleItem");
            if (!itemCls) return;
            void (^handler)(void) = ^{
                if (!gRateCvc) cc_scan();
                cc_openNative(gRateCvc);
            };
            NSString *entryIdent = [kRateIdentPrefix stringByAppendingString:@"entry"];
            id alloced = ((id (*)(id, SEL))objc_msgSend)(itemCls, @selector(alloc));
            id item = ((id (*)(id, SEL, id, id, void (^)(void)))objc_msgSend)(
                alloced, @selector(initWithTitle:identifier:handler:),
                @"切换 4G / 5G 速率", entryIdent, handler);
            if (item) {
                [mut addObject:item];
                if (origSetMenuItems) ((void (*)(id, SEL, id))origSetMenuItems)(self, @selector(setMenuItems:), mut);
            }
        }
    } @catch (__unused NSException *e) {}
}

static void cc_setMenuItems_hook(id self, SEL _cmd, NSArray *items) {
    if (!cc_isDataInstance(self)) {
        if (origSetMenuItems) ((void (*)(id, SEL, id))origSetMenuItems)(self, _cmd, items);
        return;
    }
    if (origSetMenuItems) ((void (*)(id, SEL, id))origSetMenuItems)(self, _cmd, items);
    cc_appendRateItems(self);
}

#pragma mark - 标题行居中

static void (*origItemLayout)(id, SEL) = NULL;

static void cc_fixHeaderView(id view) {
    @try {
        id item = ivarObj(view, "_menuItem");
        if (!item) return;
        NSString *ident = ivarObj(item, "_identifier");
        if (![ident isEqualToString:@"cc_merge_header"]) return;

        id title = ivarObj(view, "_titleLabel");
        id subtitle = ivarObj(view, "_subtitleLabel");

        if (title) {
            if ([title respondsToSelector:@selector(setTextAlignment:)]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(title, @selector(setTextAlignment:), 1); // NSTextAlignmentCenter
            }
            CGRect vb = [view bounds];
            CGRect lf = [title frame];
            [title setFrame:CGRectMake(0, lf.origin.y, vb.size.width, lf.size.height)];
        }
        if (subtitle && [subtitle respondsToSelector:@selector(setHidden:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(subtitle, @selector(setHidden:), YES);
        }
        id leading = ivarObj(view, "_leadingView");
        if ([leading isKindOfClass:[UIView class]]) ((UIView *)leading).hidden = YES;
        id trailing = ivarObj(view, "_trailingView");
        if ([trailing isKindOfClass:[UIView class]]) ((UIView *)trailing).hidden = YES;
        id sep = ivarObj(view, "_separatorView");
        if ([sep isKindOfClass:[UIView class]]) ((UIView *)sep).hidden = YES;
    } @catch (__unused NSException *e) {}
}

static void cc_itemLayout_hook(id self, SEL _cmd) {
    if (origItemLayout) origItemLayout(self, _cmd);
    cc_fixHeaderView(self);
    cc_scanThrottled();
}

#pragma mark - 安装 Hook（仅一次）

static void cc_tryHook(void) {
    @try {
        if (gHooked) return;
        Class c = objc_getClass("CCSwitchDataModuleViewController");
        if (!c) {
            cc_diagWrite(@"\n[tryHook] CCSwitchDataModuleViewController absent\n");
            return;
        }
        Method m = class_getInstanceMethod(c, @selector(setMenuItems:));
        if (!m) {
            cc_diagWrite(@"\n[tryHook] setMenuItems: method missing on CCSwitchDataModuleViewController\n");
            return;
        }
        origSetMenuItems = method_getImplementation(m);
        class_replaceMethod(c, @selector(setMenuItems:), (IMP)cc_setMenuItems_hook, method_getTypeEncoding(m));
        gHooked = YES;
        cc_diagWrite(@"\n[tryHook] setMenuItems: hooked on CCSwitchDataModuleViewController\n");
    } @catch (__unused NSException *e) {}
}

static void cc_installCtlHooks(void) {
    @try {
        if (gCtlHooked) return;
        Class iv = objc_getClass("CCUIMenuModuleItemView");
        if (iv) {
            Method ml = class_getInstanceMethod(iv, @selector(layoutSubviews));
            if (ml) {
                origItemLayout = (void (*)(id, SEL))method_getImplementation(ml);
                class_replaceMethod(iv, @selector(layoutSubviews), (IMP)cc_itemLayout_hook, method_getTypeEncoding(ml));
            }
        }
        gCtlHooked = YES;
    } @catch (__unused NSException *e) {}
}

#pragma mark - 设置页（Preferences 进程）隐藏 Rate 模块
// 控制器分两版：iOS14+ CCUISettingsListController（specifiers / _specifiersForIdentifiers: 体系），
// iOS11-13 CCUISettingsModulesController（identifier 数组体系）。两版共用底层
// _enabledIdentifiers / _disabledIdentifiers 与 _repopulateModuleData（对齐 CCSupport Shared 组）。
// 主路径：orig 重建标识集合后从两段数组剔除 Rate；specifier/cell 层仅作兜底隐藏。

static BOOL cc_isSpringBoard(void) {
    @try { return [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"]; }
    @catch (__unused NSException *e) {}
    return NO;
}

static BOOL cc_rateIdentifierHit(id ident) {
    @try {
        if (![ident isKindOfClass:[NSString class]] || ![(NSString *)ident length]) return NO;
        if ([(NSString *)ident isEqualToString:kRateModuleIdent]) return YES;
        return [[(NSString *)ident lowercaseString] containsString:@"cellularrate"];
    } @catch (__unused NSException *e) {}
    return NO;
}

// PSSpecifier 上读模块标识：先 identifier 属性，再 _properties 字典常见键
static NSString *cc_specIdentifier(id sp) {
    @try {
        if (!sp) return nil;
        if ([sp respondsToSelector:@selector(identifier)]) {
            id v = [sp performSelector:@selector(identifier)];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
        }
        id props = ivarObj(sp, "_properties");
        if ([props isKindOfClass:[NSDictionary class]]) {
            static const NSString *keys[] = {@"EvoCenterModuleIdentifier", @"identifier", @"moduleIdentifier"};
            for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
                id v = [(NSDictionary *)props objectForKey:keys[i]];
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL cc_specIsRate(id sp, NSString *ident) {
    if (cc_rateIdentifierHit(ident)) return YES;
    return cc_rateIdentifierHit(cc_specIdentifier(sp));
}

static NSArray *cc_filterIdentArray(NSArray *src) {
    @try {
        if (![src isKindOfClass:[NSArray class]]) return src;
        NSMutableArray *out = [NSMutableArray array];
        for (id x in src) { if (!cc_rateIdentifierHit(x)) [out addObject:x]; }
        return out;
    } @catch (__unused NSException *e) { return src; }
}

static NSArray *cc_filterSpecifierArray(NSArray *src) {
    @try {
        if (![src isKindOfClass:[NSArray class]]) return src;
        NSMutableArray *out = [NSMutableArray array];
        for (id sp in src) { if (!cc_specIsRate(sp, nil)) [out addObject:sp]; }
        return out;
    } @catch (__unused NSException *e) { return src; }
}

// ---- 通用：repopulate 后从底层标识数组剔除 Rate（两版控制器均有此方法）----
static IMP origRepopulate = NULL;

static void cc_pruneRateFromArray(id arr) {
    @try {
        if (!arr || ![arr respondsToSelector:@selector(removeObject:)]) return;
        NSArray *snap = [arr copy];
        for (id ident in snap) { if (cc_rateIdentifierHit(ident)) [arr removeObject:ident]; }
    } @catch (__unused NSException *e) {}
}

static void hk_repopulate(id self, SEL _cmd) {
    if (origRepopulate) ((void (*)(id, SEL))origRepopulate)(self, _cmd);
    @try {
        cc_pruneRateFromArray(ivarObj(self, "_enabledIdentifiers"));
        cc_pruneRateFromArray(ivarObj(self, "_disabledIdentifiers"));
    } @catch (__unused NSException *e) {}
}

// ---- iOS 14+：CCUISettingsListController（PSSpecifier 体系）----
static IMP origListSpecifiers = NULL;
static IMP origListSpecifiersForIdents = NULL;
static IMP origListCell = NULL;

static NSArray *hk_listSpecifiers(id self, SEL _cmd) {
    NSArray *orig = origListSpecifiers ? ((NSArray *(*)(id, SEL))origListSpecifiers)(self, _cmd) : nil;
    return cc_filterSpecifierArray(orig);
}

// specifiers 与入参 identifiers 按索引对齐；剔除 Rate 对应索引的 specifier（group 节点在 identifiers 之外，保留）
static NSArray *hk_listSpecifiersForIdents(id self, SEL _cmd, NSArray *idents) {
    NSArray *orig = origListSpecifiersForIdents ? ((NSArray *(*)(id, SEL, id))origListSpecifiersForIdents)(self, _cmd, idents) : nil;
    @try {
        if (![orig isKindOfClass:[NSArray class]]) return orig;
        NSUInteger n = [idents isKindOfClass:[NSArray class]] ? idents.count : 0;
        NSMutableArray *out = [NSMutableArray array];
        for (NSUInteger i = 0; i < orig.count; i++) {
            if (i < n && cc_rateIdentifierHit(idents[i])) continue;
            [out addObject:orig[i]];
        }
        return out;
    } @catch (__unused NSException *e) { return orig; }
}

static NSString *cc_listRowIdent(id self, NSIndexPath *ip) {
    @try {
        if ([self respondsToSelector:@selector(_identifierAtIndexPath:)]) {
            id ident = [self performSelector:@selector(_identifierAtIndexPath:) withObject:ip];
            if ([ident isKindOfClass:[NSString class]] && [(NSString *)ident length]) return ident;
        }
        if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
            id sp = [self performSelector:@selector(specifierAtIndexPath:) withObject:ip];
            return cc_specIdentifier(sp);
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static UITableViewCell *hk_listCell(id self, SEL _cmd, __unused id tv, NSIndexPath *ip) {
    UITableViewCell *cell = origListCell ? ((UITableViewCell *(*)(id, SEL, id, id))origListCell)(self, _cmd, tv, ip) : nil;
    @try {
        if (cc_rateIdentifierHit(cc_listRowIdent(self, ip)) && cell) cell.hidden = YES;
    } @catch (__unused NSException *e) {}
    return cell;
}

// ---- iOS 11-13：CCUISettingsModulesController（identifier 数组体系）----
static IMP origModIdentsInSection = NULL;
static IMP origModCellForRow = NULL;
static IMP origModIdentAtIndex = NULL;

static NSArray *hk_modIdentsInSection(id self, SEL _cmd, NSUInteger section) {
    NSArray *orig = origModIdentsInSection ? ((NSArray *(*)(id, SEL, NSUInteger))origModIdentsInSection)(self, _cmd, section) : nil;
    return cc_filterIdentArray(orig);
}

static NSString *cc_modRowIdent(id self, NSIndexPath *ip) {
    @try {
        if (origModIdentAtIndex) {
            id ident = ((id (*)(id, SEL, id))origModIdentAtIndex)(self, NSSelectorFromString(@"_identifierAtIndexPath:"), ip);
            if ([ident isKindOfClass:[NSString class]] && [(NSString *)ident length]) return ident;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static UITableViewCell *hk_modCellForRow(id self, SEL _cmd, __unused id tv, NSIndexPath *ip) {
    UITableViewCell *cell = origModCellForRow ? ((UITableViewCell *(*)(id, SEL, id, id))origModCellForRow)(self, _cmd, tv, ip) : nil;
    @try {
        if (cc_rateIdentifierHit(cc_modRowIdent(self, ip)) && cell) cell.hidden = YES;
    } @catch (__unused NSException *e) {}
    return cell;
}

static BOOL cc_installOnSettingsClass(Class c) {
    if (!c) return NO;
    BOOL installed = NO;
    NSString *cn = NSStringFromClass(c);

    // 通用：repopulate 后剔除底层标识数组（两版控制器均有此方法）
    Method mRep = class_getInstanceMethod(c, @selector(_repopulateModuleData));
    if (mRep && !origRepopulate) {
        origRepopulate = method_getImplementation(mRep);
        class_replaceMethod(c, @selector(_repopulateModuleData), (IMP)hk_repopulate, method_getTypeEncoding(mRep));
        installed = YES;
    }

    BOOL isList = [cn isEqualToString:@"CCUISettingsListController"];
    BOOL isMod  = [cn isEqualToString:@"CCUISettingsModulesController"];

    if (isList || (!isMod && class_getInstanceMethod(c, @selector(specifiers)))) {
        Method mSpec = class_getInstanceMethod(c, @selector(specifiers));
        if (mSpec && !origListSpecifiers) {
            origListSpecifiers = method_getImplementation(mSpec);
            class_replaceMethod(c, @selector(specifiers), (IMP)hk_listSpecifiers, method_getTypeEncoding(mSpec));
            installed = YES;
        }
        Method mSpecI = class_getInstanceMethod(c, NSSelectorFromString(@"_specifiersForIdentifiers:"));
        if (mSpecI && !origListSpecifiersForIdents) {
            origListSpecifiersForIdents = method_getImplementation(mSpecI);
            class_replaceMethod(c, NSSelectorFromString(@"_specifiersForIdentifiers:"), (IMP)hk_listSpecifiersForIdents, method_getTypeEncoding(mSpecI));
            installed = YES;
        }
        Method mCell = class_getInstanceMethod(c, @selector(tableView:cellForRowAtIndexPath:));
        if (mCell && !origListCell) {
            origListCell = method_getImplementation(mCell);
            class_replaceMethod(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)hk_listCell, method_getTypeEncoding(mCell));
            installed = YES;
        }
    }

    if (isMod || class_getInstanceMethod(c, NSSelectorFromString(@"_identifiersInSection:"))) {
        SEL s1 = NSSelectorFromString(@"_identifiersInSection:");
        Method m1 = class_getInstanceMethod(c, s1);
        if (m1 && !origModIdentsInSection) {
            origModIdentsInSection = method_getImplementation(m1);
            class_replaceMethod(c, s1, (IMP)hk_modIdentsInSection, method_getTypeEncoding(m1));
            installed = YES;
        }
        SEL sIdent = NSSelectorFromString(@"_identifierAtIndexPath:");
        Method mIdent = class_getInstanceMethod(c, sIdent);
        if (mIdent) origModIdentAtIndex = method_getImplementation(mIdent);
        Method mCell = class_getInstanceMethod(c, @selector(tableView:cellForRowAtIndexPath:));
        if (mCell && !origModCellForRow) {
            origModCellForRow = method_getImplementation(mCell);
            class_replaceMethod(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)hk_modCellForRow, method_getTypeEncoding(mCell));
            installed = YES;
        }
    }
    if (installed) {
        cc_diagWrite([NSString stringWithFormat:@"\n[hook] installed on %@\n", cn]);
    }
    return installed;
}

static BOOL gSettingsHooked = NO;

static void cc_installSettingsHooks(void) {
    @try {
        if (gSettingsHooked) return;
        BOOL any = NO;
        const char *names[] = {
            "CCUISettingsListController", "CCUISettingsModulesController",
            "CCSProvidedListController", "PSControlCenterSettingsDetail", "PSMCCSettingsDetail",
            "CCSHPPreferencesListController"
        };
        for (int i = 0; i < (int)(sizeof(names) / sizeof(names[0])); i++) {
            Class c = objc_getClass(names[i]);
            if (c && cc_installOnSettingsClass(c)) any = YES;
        }
        // 运行时兜底：兼容改名/重构（具备 repopulate / identifiersInSection / specifiers 之一的控制中心设置控制器）
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        if (classes) {
            for (unsigned int i = 0; i < count; i++) {
                Class c = classes[i];
                NSString *cname = NSStringFromClass(c);
                BOOL hitName = [cname containsString:@"Settings"] || [cname containsString:@"ControlCenter"] ||
                    [cname containsString:@"Provided"] || [cname hasSuffix:@"Detail"] ||
                    [cname containsString:@"ModulesController"] || [cname containsString:@"ModuleDescription"] ||
                    [cname containsString:@"Preferences"];
                if (!hitName) continue;
                BOOL has = class_getInstanceMethod(c, @selector(_repopulateModuleData)) ||
                           class_getInstanceMethod(c, NSSelectorFromString(@"_identifiersInSection:")) ||
                           class_getInstanceMethod(c, @selector(specifiers));
                if (has && cc_installOnSettingsClass(c)) any = YES;
            }
            free(classes);
        }
        if (any) gSettingsHooked = YES;
    } @catch (__unused NSException *e) {}
}

// 监听系统 bundle 加载通知，ControlCenterSettings bundle 注册后再补挂设置钩子（对齐 CCSupport）
static void cc_onBundleDidLoad(CFNotificationCenterRef __unused center, void *__unused observer,
                               CFStringRef __unused name, const void *object, CFDictionaryRef __unused userInfo) {
    // 通知回调可能在后台 worker 线程；模块实例化/loadView/CA 事务必须在主线程，
    // 因此只在回调线程做 bundle 判定，其余 hook/扫描/实例化全部投递主线程执行。
    if (!object) return;
    NSBundle *bundle = nil;
    @try {
        bundle = (__bridge NSBundle *)object;
        if (![bundle isKindOfClass:[NSBundle class]]) return;
        NSString *ident = [bundle bundleIdentifier];
        if (![ident isKindOfClass:[NSString class]]) return;
        // 控制中心相关 bundle（设置面板 / 切SIM / 切速率）可能晚于 constructor 加载，
        // 收到加载通知后补挂 Data 菜单 hook、菜单视图 hook 与设置钩子，覆盖晚加载时序。
        BOOL ccBundle = [ident isEqualToString:@"com.apple.ControlCenterSettings"] ||
                        [ident isEqualToString:@"netskao.ccswitchdatamodule"] ||
                        [ident isEqualToString:@"netskao.cccellularratemodule"];
        if (!ccBundle) return;
    } @catch (__unused NSException *e) { return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            cc_diagWrite(@"\n[onBundleDidLoad] cc bundle loaded\n");
            cc_tryHook();
            cc_installCtlHooks();
            cc_installSettingsHooks();
            cc_diagCollect();
            cc_scan();
        } @catch (__unused NSException *e) {}
    });
}


#pragma mark - 拦截 Data 模块主动退出整个 CC 面板
// 切 SIM 后 Data 动作回调主动调 SBControlCenterController dismissAnimated: 退出整个面板；
// 切 5G/4G 不走此路径。仅当调用栈来自 CCSwitchDataModule 时拦截（保留面板，
// 菜单由框架容器照常收起）；手势/正常收起栈上无模块帧，正常放行。

static IMP origSBAnimated = NULL;
static IMP origSBAnimatedComp = NULL;
static BOOL gSBHooked = NO;

static BOOL cc_stackFromData(void) {
    @try {
        NSArray *st = [NSThread callStackSymbols];
        for (NSString *f in st) { if ([f containsString:@"CCSwitchDataModule"]) return YES; }
    } @catch (__unused NSException *e) {}
    return NO;
}

static void hk_sbDismissAnimated(id self, SEL _cmd, BOOL animated) {
    if (cc_stackFromData()) return;
    if (origSBAnimated) ((void (*)(id, SEL, BOOL))origSBAnimated)(self, _cmd, animated);
}

static void hk_sbDismissAnimatedComp(id self, SEL _cmd, BOOL animated, id comp) {
    if (cc_stackFromData()) return;
    if (origSBAnimatedComp) ((void (*)(id, SEL, BOOL, id))origSBAnimatedComp)(self, _cmd, animated, comp);
}

static void cc_installSBHooks(void) {
    @try {
        if (gSBHooked) return;
        Class sb = objc_getClass("SBControlCenterController");
        if (!sb) return;
        Method m1 = class_getInstanceMethod(sb, @selector(dismissAnimated:));
        if (m1) {
            origSBAnimated = method_getImplementation(m1);
            class_replaceMethod(sb, @selector(dismissAnimated:), (IMP)hk_sbDismissAnimated, method_getTypeEncoding(m1));
        }
        Method m2 = class_getInstanceMethod(sb, NSSelectorFromString(@"dismissAnimated:completion:"));
        if (m2) {
            origSBAnimatedComp = method_getImplementation(m2);
            class_replaceMethod(sb, NSSelectorFromString(@"dismissAnimated:completion:"), (IMP)hk_sbDismissAnimatedComp, method_getTypeEncoding(m2));
        }
        gSBHooked = YES;
    } @catch (__unused NSException *e) {}
}

#pragma mark - === DIAG 只读采集（临时，定位后撤除）===

static NSString *cc_diagPath(void) { return @"/var/mobile/Library/Preferences/ccdiag.log"; }

extern int _NSGetExecutablePath(char *buf, uint32_t *bufsize);
static NSString *cc_diagExecPath(void) {
    char buf[4096]; uint32_t n = sizeof(buf);
    if (_NSGetExecutablePath(buf, &n) == 0) return [NSString stringWithUTF8String:buf];
    return @"(unknown)";
}

static void cc_diagWrite(NSString *line) {
    @try {
        NSArray *paths = @[cc_diagPath(), @"/var/tmp/ccdiag.log"];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *p in paths) {
            FILE *fp = fopen([p UTF8String], "a");
            if (fp) {
                fwrite([d bytes], 1, [d length], fp);
                fclose(fp);
            }
        }
    } @catch (__unused NSException *e) {}
}

// 极简描述：只判空/类名/count，不遍历元素、不 retain 元素
static NSString *cc_diagDesc(id v) {
    @try {
        if (!v) return @"(nil)";
        if ([v isKindOfClass:[NSString class]]) return v;
        if ([v isKindOfClass:[NSArray class]]) return [NSString stringWithFormat:@"[array %lu]", (unsigned long)[v count]];
        if ([v isKindOfClass:[NSSet class]]) return [NSString stringWithFormat:@"[set %lu]", (unsigned long)[v count]];
        if ([v isKindOfClass:[NSDictionary class]]) return [NSString stringWithFormat:@"{dict %lu}", (unsigned long)[v count]];
        return [NSString stringWithFormat:@"<%@>", NSStringFromClass([v class])];
    } @catch (__unused NSException *e) { return @"(err)"; }
}

static BOOL cc_diagClsHit(NSString *n) {
    return [n containsString:@"ControlCenter"] || [n containsString:@"Settings"] ||
           [n containsString:@"Repository"] || [n containsString:@"ModuleManager"] ||
           [n containsString:@"ListController"] || [n containsString:@"ModulesController"];
}

static NSString *cc_diagMethodNames(Class c) {
    @try {
        unsigned int mc = 0; Method *ms = class_copyMethodList(c, &mc);
        NSMutableString *s = [NSMutableString string];
        for (unsigned int i = 0; i < mc; i++) {
            [s appendFormat:@" %s", sel_getName(method_getName(ms[i]))];
        }
        if (ms) free(ms);
        return s;
    } @catch (__unused NSException *e) { return @""; }
}

static NSString *cc_diagSuperChain(id o) {
    @try {
        NSMutableString *s = [NSMutableString string];
        Class c = [o class];
        while (c) { [s appendFormat:@"%@ -> ", NSStringFromClass(c)]; c = class_getSuperclass(c); }
        return s;
    } @catch (__unused NSException *e) { return @""; }
}

static BOOL cc_diagIsSettingsVC(NSString *n) {
    return [n containsString:@"ControlCenterSettingsDetail"] ||
           [n containsString:@"MCCSettingsDetail"] ||
           [n containsString:@"ProvidedListController"] ||
           [n containsString:@"SettingsListController"] ||
           [n containsString:@"SettingsModulesController"] ||
           [n containsString:@"ModuleDescription"];
}

static void cc_diagDumpClasses(void) {
    @try {
        unsigned int cnt = 0;
        Class *cs = objc_copyClassList(&cnt);
        NSMutableString *out = [NSMutableString stringWithString:@"\n--- classes ---\n"];
        SEL selKeys[] = { @selector(_repopulateModuleData), @selector(specifiers),
                          NSSelectorFromString(@"_specifiersForIdentifiers:"),
                          NSSelectorFromString(@"_identifiersInSection:"),
                          NSSelectorFromString(@"_identifierAtIndexPath:"),
                          @selector(tableView:cellForRowAtIndexPath:) };
        const char *selNames[] = {"repopulate", "specifiers", "specifiersForIdents", "identsInSection", "identAtIndex", "cellForRow"};
        for (unsigned int i = 0; i < cnt; i++) {
            Class c = cs[i];
            NSString *n = NSStringFromClass(c);
            if (!cc_diagClsHit(n)) continue;
            NSMutableString *m = [NSMutableString string];
            for (int k = 0; k < 6; k++) {
                if (class_getInstanceMethod(c, selKeys[k])) [m appendFormat:@" %s", selNames[k]];
            }
            [out appendFormat:@"%@{%@}\n", n, m];
            // 候选设置/列表控制器：额外列实例方法名，定位真实落点
            if ([n containsString:@"ListController"] || [n hasSuffix:@"SettingsDetail"] ||
                [n containsString:@"ModuleSettings"] || [n containsString:@"ModuleManager"] ||
                [n containsString:@"Detail"] || [n containsString:@"Provider"] ||
                [n containsString:@"Repository"] || [n containsString:@"Manager"]) {
                [out appendFormat:@"  methods:%@\n", cc_diagMethodNames(c)];
            }
        }
        if (cs) free(cs);
        cc_diagWrite(out);
    } @catch (__unused NSException *e) {}
}

static void cc_diagDumpIvars(id inst) {
    @try {
        if (!inst) return;
        unsigned int ivcnt = 0;
        Ivar *ivs = class_copyIvarList([inst class], &ivcnt);
        NSMutableString *out = [NSMutableString stringWithFormat:@"\n<%@> ivars:\n", NSStringFromClass([inst class])];
        for (unsigned int i = 0; i < ivcnt; i++) {
            const char *nm = ivar_getName(ivs[i]);
            @try {
                id v = object_getIvar(inst, ivs[i]);
                [out appendFormat:@"  %s = %@\n", nm, cc_diagDesc(v)];
            } @catch (__unused NSException *e) {}
        }
        if (ivs) free(ivs);
        cc_diagWrite(out);
    } @catch (__unused NSException *e) {}
}

static void cc_diagWalkVC(UIViewController *vc, NSMutableSet *seen) {
    @try {
        if (!vc || [seen containsObject:vc]) return;
        [seen addObject:vc];
        NSString *cn = NSStringFromClass([vc class]);
        if (cc_diagClsHit(cn)) cc_diagDumpIvars(vc);
        for (UIViewController *ch in vc.childViewControllers) cc_diagWalkVC(ch, seen);
        if (vc.presentedViewController) cc_diagWalkVC(vc.presentedViewController, seen);
    } @catch (__unused NSException *e) {}
}

// 只读：把单个 PSSpecifier 的可读字段写成一行（不 retain、不解构内部）
static NSString *cc_diagSpecLine(id sp) {
    @try {
        if (!sp) return @"(nil)";
        NSString *ident = nil, *label = nil;
        if ([sp respondsToSelector:@selector(identifier)])
            ident = [sp performSelector:@selector(identifier)];
        if ([sp respondsToSelector:@selector(name)])
            label = [sp performSelector:@selector(name)];
        NSMutableString *props = [NSMutableString string];
        id pv = ivarObj(sp, "_properties");
        if ([pv isKindOfClass:[NSDictionary class]]) {
            NSArray *keys = [(NSDictionary *)pv allKeys];
            for (id k in keys) {
                id v = [(NSDictionary *)pv objectForKey:k];
                if ([v isKindOfClass:[NSString class]])
                    [props appendFormat:@" %@=\"%@\"", k, v];
                else
                    [props appendFormat:@" %@=<%@>", k, cls(v)];
            }
        }
        return [NSString stringWithFormat:@"ident=%@ label=%@%@", cc_diagDesc(ident), cc_diagDesc(label), props];
    } @catch (__unused NSException *e) { return @"(err)"; }
}

// 遍历 VC 树，收集控制中心设置列表候选控制器（只读）
static void cc_diagWalkDetail(UIViewController *vc, NSMutableSet *seen, NSMutableArray *details) {
    @try {
        if (!vc || [seen containsObject:vc]) return;
        [seen addObject:vc];
        NSString *cn = NSStringFromClass([vc class]);
        if (cc_diagIsSettingsVC(cn)) [details addObject:vc];
        for (UIViewController *ch in vc.childViewControllers) cc_diagWalkDetail(ch, seen, details);
        if (vc.presentedViewController) cc_diagWalkDetail(vc.presentedViewController, seen, details);
    } @catch (__unused NSException *e) {}
}

static void cc_diagDumpDetailSpecifiers(void) {
    @try {
        NSMutableSet *seen = [NSMutableSet set];
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (!w.rootViewController) continue;
            NSMutableArray *details = [NSMutableArray array];
            cc_diagWalkDetail(w.rootViewController, seen, details);
            for (UIViewController *d in details) {
                NSMutableString *out = [NSMutableString stringWithFormat:@"\n<%@> chain: %@\n",
                    NSStringFromClass([d class]), cc_diagSuperChain(d)];
                if ([d respondsToSelector:@selector(specifiers)]) {
                    NSArray *sps = [d performSelector:@selector(specifiers)];
                    if ([sps isKindOfClass:[NSArray class]]) {
                        for (id sp in sps) [out appendFormat:@"  - %@\n", cc_diagSpecLine(sp)];
                    } else {
                        [out appendFormat:@"  (specifiers=%@)\n", cc_diagDesc(sps)];
                    }
                } else {
                    [out appendFormat:@"  (no specifiers)\n"];
                }
                cc_diagWrite(out);
            }
        }
    } @catch (__unused NSException *e) {}
}

// 只读：枚举底层 provider/manager/repository 类是否存在及其方法签名。
// 不实例化、不调用实例方法：裸 new 出未就绪实例在 SB 启动早期访问内部 ivar 会段错误崩溃。
static void cc_diagDumpProviderIdents(void) {
    @try {
        const char *names[] = {"CCSModuleSettingsProvider", "CCUIModuleSettingsManager", "CCSModuleRepository"};
        for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
            Class c = objc_getClass(names[i]);
            if (!c) {
                cc_diagWrite([NSString stringWithFormat:@"\n%s: <absent>\n", names[i]]);
                continue;
            }
            NSMutableString *out = [NSMutableString stringWithFormat:@"\n%s:\n", names[i]];
            [out appendFormat:@"  methods:%@\n", cc_diagMethodNames(c)];
            cc_diagWrite(out);
        }
    } @catch (__unused NSException *e) {}
}

static void cc_diagCollect(void) {
    @try {
        BOOL sb = cc_isSpringBoard();
        cc_diagWrite([NSString stringWithFormat:@"\n===== %@ pid=%d bundle=%@ exec=%@ sb=%@ =====\n",
                      kDiagVersion, getpid(), [[NSBundle mainBundle] bundleIdentifier],
                      cc_diagExecPath(), sb ? @"Y" : @"N"]);
        // 类名枚举只读运行时、不碰实例，两进程都安全
        cc_diagDumpClasses();
        // 设置页详情控制器与底层 provider 标识数组（两进程都遍历 windows 定位候选 VC）
        cc_diagDumpDetailSpecifiers();
        cc_diagDumpProviderIdents();
        if (!sb) {
            NSMutableSet *seen = [NSMutableSet set];
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (w.rootViewController) cc_diagWalkVC(w.rootViewController, seen);
            }
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - Entry

__attribute__((constructor)) static void cc_merge_init(void) {
    // DIAG：进程身份直写，不经 main queue，先确认 dylib 注入到哪些进程。
    cc_diagCollect();
    CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), NULL,
        cc_onBundleDidLoad, (CFStringRef)NSBundleDidLoadNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    dispatch_async(dispatch_get_main_queue(), ^{
        cc_installAll();
        cc_scan();
        // 有限次兜底：覆盖模块/控制器晚加载；不再常驻轮询，后续由 layoutSubviews 事件补扫。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ cc_installAll(); cc_scan(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ cc_installAll(); cc_scan(); });
        // DIAG：多轮只读采集（进程启动后 + 设置页打开后）
        cc_diagCollect();
        for (NSNumber *t in @[@0.5, @1.5, @3.5, @6.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ cc_diagCollect(); });
        }
    });
}

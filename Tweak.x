#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// 合并 CCSwitchData（切 SIM）与 CCCellularRate（切 5G/4G）：
//  - 在 Data 菜单内联复用 Rate 原生 5G/4G 菜单项（原生 handler + 勾选态）；
//  - 设置页隐藏 Rate 模块行；
//  - 拦截 Data 主动退出整个 CC 面板，仅保留框架自身的菜单收起/手势收起。

static NSString *const kRateIdentPrefix = @"cc_merge_rate_";
static NSString *const kRateModuleIdent = @"netskao.cccellularratemodule";

static id gDataCvc = nil;
static id gRateCtl = nil, gRateCvc = nil, gRateModule = nil;
static id gManager = nil;
static BOOL gLocated = NO;

static IMP origSetMenuItems = NULL;
static BOOL gHooked = NO, gCtlHooked = NO;

static void cc_appendRateItems(id self);
static void cc_tryHook(void);
static void cc_installCtlHooks(void);
static void cc_installSettingsHooks(void);
static void cc_installSBHooks(void);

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

static BOOL hitRate(NSString *s) { return s && [[s lowercaseString] containsString:@"cellularrate"]; }
static BOOL hitData(NSString *s)  { return s && [[s lowercaseString] containsString:@"switchdata"]; }

// 类层级命中缓存：纯枚举结果缓存，不读实例变量；0=none 1=data 2=rate，
// 避免菜单重建/视图扫描高频重复父类链匹配与字符串小写分配。
static NSMutableDictionary *sClassHitCache = nil;

static NSInteger cc_classHit(Class c) {
    @try {
        if (!c) return 0;
        NSString *cn = NSStringFromClass(c);
        if (!sClassHitCache) sClassHitCache = [[NSMutableDictionary alloc] init];
        NSNumber *cached = sClassHitCache[cn];
        if (cached) return cached.integerValue;
        NSInteger hit = 0;
        Class cur = c;
        while (cur) {
            NSString *name = NSStringFromClass(cur);
            if (hitData(name)) { hit = 1; break; }
            if (hitRate(name)) { hit = 2; break; }
            cur = class_getSuperclass(cur);
        }
        sClassHitCache[cn] = @(hit);
        return hit;
    } @catch (__unused NSException *e) {}
    return 0;
}

static BOOL cc_isDataInstance(id self) {
    return cc_classHit([self class]) == 1;
}

static void cc_resolve(UIView *v) {
    @try {
        id r = [v nextResponder];
        while (r) {
            if ([r isKindOfClass:[UIViewController class]]) {
                id module = ivarObj(r, "_contentModule");
                id cvc    = ivarObj(r, "_contentViewController");
                NSString *ident = ivarObj(r, "_moduleIdentifier");
                NSInteger hit = module ? cc_classHit([module class]) : 0;
                if (hit == 0 && ident) hit = hitData(ident) ? 1 : (hitRate(ident) ? 2 : 0);
                if (hit == 1) { gDataCvc = cvc; return; }
                if (hit == 2) { gRateCtl = r; gRateCvc = cvc; gRateModule = module; return; }
            }
            r = [r nextResponder];
        }
    } @catch (__unused NSException *e) {}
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

static NSTimeInterval gLastFullScan = 0;

static void cc_scan(void) {
    @try {
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        // 定位完成后跳过全树遍历；保留 4s 兜底重扫，覆盖面板关闭再打开后的实例重建。
        if (!gLocated || now - gLastFullScan > 4.0) {
            for (UIWindow *w in [UIApplication sharedApplication].windows) cc_walk(w);
            gLastFullScan = now;
            gLocated = (gDataCvc && gRateCvc);
        }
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
        } else {
            // 兜底：Rate 原生项取不到，保留单一入口项唤起 Rate
            Class itemCls = objc_getClass("CCUIMenuModuleItem");
            if (itemCls) {
                void (^handler)(void) = ^{
                    if (!gRateCvc) cc_scan();
                    cc_openNative(gRateCvc);
                };
                NSString *entryIdent = [kRateIdentPrefix stringByAppendingString:@"entry"];
                id alloced = ((id (*)(id, SEL))objc_msgSend)(itemCls, @selector(alloc));
                id item = ((id (*)(id, SEL, id, id, void (^)(void)))objc_msgSend)(
                    alloced, @selector(initWithTitle:identifier:handler:),
                    @"切换 4G / 5G 速率", entryIdent, handler);
                if (item) [mut addObject:item];
            }
        }
        if (origSetMenuItems && mut.count > 0)
            ((void (*)(id, SEL, id))origSetMenuItems)(self, @selector(setMenuItems:), mut);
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
            [title setFrame:CGRectMake(0, lf.origin.y, CGRectGetWidth(vb), CGRectGetHeight(lf))];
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
        if (!c) return;
        Method m = class_getInstanceMethod(c, @selector(setMenuItems:));
        if (!m) return;
        origSetMenuItems = method_getImplementation(m);
        class_replaceMethod(c, @selector(setMenuItems:), (IMP)cc_setMenuItems_hook, method_getTypeEncoding(m));
        gHooked = YES;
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

#pragma mark - 设置页（Preferences 进程）隐藏 Rate 行
// 口径：只读返回层剔除 Rate 标识/行 + 显示层隐藏 cell、行高归零；
// 不写 self 的 NSMutableArray/NSMutableDictionary，不碰 repopulate/viewWillAppear。

// 从 PSSpecifier 的 _properties 字典读模块标识（键数组静态化，避免逐条临时分配）
static const NSArray *cc_specIdentKeys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"EvoCenterModuleIdentifier", @"identifier", @"moduleIdentifier"];
    });
    return keys;
}

static NSString *cc_specModuleIdent(id sp) {
    @try {
        id props = ivarObj(sp, "_properties");
        if ([props isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in cc_specIdentKeys()) {
                id v = [(NSDictionary *)props objectForKey:k];
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static NSArray *cc_filterIdents(NSArray *src) {
    @try {
        if (![src isKindOfClass:[NSArray class]]) return src;
        NSMutableArray *out = [NSMutableArray array];
        for (id x in src) { if (![x isEqualToString:kRateModuleIdent]) [out addObject:x]; }
        return out;
    } @catch (__unused NSException *e) { return src; }
}

static NSArray *cc_filterSpecifiers(NSArray *src) {
    @try {
        if (![src isKindOfClass:[NSArray class]]) return src;
        NSMutableArray *out = [NSMutableArray array];
        for (id sp in src) { if (![cc_specModuleIdent(sp) isEqualToString:kRateModuleIdent]) [out addObject:sp]; }
        return out;
    } @catch (__unused NSException *e) { return src; }
}

static IMP origIdentsInSection = NULL;
static IMP origSpecifiersForIdents = NULL;
static IMP origSpecifiers = NULL;
static IMP origSpecifierAtIndex = NULL;
static IMP origIdentAtIndex = NULL;
static IMP origCellForRow = NULL;
static IMP origHeightForRow = NULL;
static BOOL gSettingsHooked = NO;

static NSArray *hk_identsInSection(id self, SEL _cmd, NSInteger section) {
    NSArray *orig = origIdentsInSection ? ((NSArray *(*)(id, SEL, NSInteger))origIdentsInSection)(self, _cmd, section) : nil;
    return cc_filterIdents(orig);
}

static NSArray *hk_specifiersForIdents(id self, SEL _cmd, NSArray *idents) {
    NSArray *orig = origSpecifiersForIdents ? ((NSArray *(*)(id, SEL, id))origSpecifiersForIdents)(self, _cmd, idents) : nil;
    return cc_filterSpecifiers(orig);
}

static NSArray *hk_specifiers(id self, SEL _cmd) {
    NSArray *orig = origSpecifiers ? ((NSArray *(*)(id, SEL))origSpecifiers)(self, _cmd) : nil;
    return cc_filterSpecifiers(orig);
}

// 主动调框架内部方法取该行模块标识（只读，不改任何集合）；
// 同一行在 cellForRow/heightForRow 间复用结果，避免重复读 ivar/字典。
static SEL sSelIdentAtIndex = NULL;
static SEL sSelSpecAtIndex = NULL;
static NSIndexPath *sLastIp = nil;
static NSString *sLastIdent = nil;

static NSString *cc_rowIdent(id self, NSIndexPath *ip) {
    @try {
        if (!sSelIdentAtIndex) {
            sSelIdentAtIndex = NSSelectorFromString(@"_identifierAtIndexPath:");
            sSelSpecAtIndex = NSSelectorFromString(@"specifierAtIndexPath:");
        }
        if (sLastIp && [sLastIp isEqual:ip]) return sLastIdent;
        NSString *ident = nil;
        if (origIdentAtIndex) {
            id v = ((id (*)(id, SEL, id))origIdentAtIndex)(self, sSelIdentAtIndex, ip);
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ident = v;
        }
        if (!ident && origSpecifierAtIndex) {
            id sp = ((id (*)(id, SEL, id))origSpecifierAtIndex)(self, sSelSpecAtIndex, ip);
            ident = cc_specModuleIdent(sp);
        }
        sLastIp = ip;
        sLastIdent = ident;
        return ident;
    } @catch (__unused NSException *e) {}
    return nil;
}

static UITableViewCell *hk_cellForRow(id self, SEL _cmd, __unused id tv, NSIndexPath *ip) {
    UITableViewCell *cell = origCellForRow ? ((UITableViewCell *(*)(id, SEL, id, id))origCellForRow)(self, _cmd, tv, ip) : nil;
    NSString *ident = cc_rowIdent(self, ip);
    @try { cell.hidden = [ident isEqualToString:kRateModuleIdent]; } @catch (__unused NSException *e) {}
    return cell;
}

static CGFloat hk_heightForRow(id self, SEL _cmd, __unused id tv, NSIndexPath *ip) {
    @try {
        NSString *ident = cc_rowIdent(self, ip);
        if ([ident isEqualToString:kRateModuleIdent]) return 0;
    } @catch (__unused NSException *e) {}
    return origHeightForRow ? ((CGFloat (*)(id, SEL, id, id))origHeightForRow)(self, _cmd, tv, ip) : 44.0;
}

static void cc_installSettingsHooks(void) {
    @try {
        if (gSettingsHooked) return;
        Class c = objc_getClass("CCUISettingsListController");
        if (!c) return;

        SEL s1 = NSSelectorFromString(@"_identifiersInSection:");
        Method m1 = class_getInstanceMethod(c, s1);
        if (m1) {
            origIdentsInSection = method_getImplementation(m1);
            class_replaceMethod(c, s1, (IMP)hk_identsInSection, method_getTypeEncoding(m1));
        }
        SEL s2 = NSSelectorFromString(@"_specifiersForIdentifiers:");
        Method m2 = class_getInstanceMethod(c, s2);
        if (m2) {
            origSpecifiersForIdents = method_getImplementation(m2);
            class_replaceMethod(c, s2, (IMP)hk_specifiersForIdents, method_getTypeEncoding(m2));
        }
        Method m3 = class_getInstanceMethod(c, @selector(specifiers));
        if (m3) {
            origSpecifiers = method_getImplementation(m3);
            class_replaceMethod(c, @selector(specifiers), (IMP)hk_specifiers, method_getTypeEncoding(m3));
        }

        SEL s5 = NSSelectorFromString(@"specifierAtIndexPath:");
        Method m5 = class_getInstanceMethod(c, s5);
        if (m5) origSpecifierAtIndex = method_getImplementation(m5);

        SEL s6 = NSSelectorFromString(@"_identifierAtIndexPath:");
        Method m6 = class_getInstanceMethod(c, s6);
        if (m6) origIdentAtIndex = method_getImplementation(m6);

        SEL s7 = NSSelectorFromString(@"tableView:cellForRowAtIndexPath:");
        Method m7 = class_getInstanceMethod(c, s7);
        if (m7) {
            origCellForRow = method_getImplementation(m7);
            class_replaceMethod(c, s7, (IMP)hk_cellForRow, method_getTypeEncoding(m7));
        }

        SEL s8 = NSSelectorFromString(@"tableView:heightForRowAtIndexPath:");
        Method m8 = class_getInstanceMethod(c, s8);
        if (m8) {
            origHeightForRow = method_getImplementation(m8);
            class_replaceMethod(c, s8, (IMP)hk_heightForRow, method_getTypeEncoding(m8));
        }

        gSettingsHooked = YES;
    } @catch (__unused NSException *e) {}
}

#pragma mark - 拦截 Data 模块主动退出整个 CC 面板
// 切 SIM 后 Data 动作回调主动调 SBControlCenterController dismissAnimated: 退出整个面板；
// 切 5G/4G 不走此路径。仅当调用栈来自 CCSwitchDataModule 时拦截（保留面板，
// 菜单由框架容器照常收起）；手势/正常收起栈上无模块帧，正常放行。

static IMP origSBAnimated = NULL;
static IMP origSBAnimatedComp = NULL;
static BOOL gSBHooked = NO;
static NSTimeInterval gLastStackCheck = 0;
static BOOL gLastStackFromData = NO;

static BOOL cc_stackFromData(void) {
    @try {
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        if (gLastStackCheck != 0 && now - gLastStackCheck < 0.2) return gLastStackFromData;
        BOOL fromData = NO;
        NSArray *st = [NSThread callStackSymbols];
        for (NSString *f in st) { if ([f containsString:@"CCSwitchDataModule"]) { fromData = YES; break; } }
        gLastStackCheck = now;
        gLastStackFromData = fromData;
        return fromData;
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

#pragma mark - Entry

__attribute__((constructor)) static void cc_merge_init(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        cc_installAll();
        cc_scan();
        // 有限次兜底：覆盖模块/控制器晚加载；不再常驻轮询，后续由 layoutSubviews 事件补扫。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ cc_installAll(); cc_scan(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ cc_installAll(); cc_scan(); });
    });
}

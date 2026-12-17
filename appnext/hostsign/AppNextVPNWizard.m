// AppNext 1.5.5: AppNextVPN entry on the store start wizard
// (welcome / first-setup screen). Appended to SideStoreHooks.m
// by transform.py step_extras. Fail-soft: only adds a button
// when a welcome label is on screen; the existing login flow
// is untouched. Export writes the same AppNextVPN.conf /
// AppNextDNS.mobileconfig as the host settings page.

static NSString *SSAppNextVPNConfText(void) {
    return @"[Interface]\n"
        "PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=\n"
        "Address = 10.7.0.10/24\n"
        "DNS = 94.140.14.14, 94.140.15.15\n"
        "\n"
        "[Peer]\n"
        "PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=\n"
        "AllowedIPs = 10.7.0.0/24\n"
        "Endpoint = 127.0.0.1:51820\n"
        "PersistentKeepalive = 25\n";
}

static NSString *SSAppNextDNSProfileText(void) {
    return @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n<dict>\n"
        "<key>PayloadContent</key>\n<array>\n<dict>\n"
        "<key>DNSSettings</key>\n<dict>\n"
        "<key>DNSProtocol</key>\n<string>HTTPS</string>\n"
        "<key>ServerAddresses</key>\n<array>\n"
        "<string>94.140.14.14</string>\n"
        "<string>94.140.15.15</string>\n</array>\n"
        "<key>ServerURL</key>\n"
        "<string>https://dns.adguard-dns.com/dns-query</string>\n"
        "</dict>\n"
        "<key>PayloadDescription</key>\n"
        "<string>AdGuard DNS（広告ブロック）への暗号化DNSです。"
        "VPNではないのでAppNextVPNと併用できます。</string>\n"
        "<key>PayloadDisplayName</key>\n"
        "<string>AppNextDNS（AdGuard DNS）</string>\n"
        "<key>PayloadIdentifier</key>\n"
        "<string>com.d51youkun.appnext.dns</string>\n"
        "<key>PayloadType</key>\n"
        "<string>com.apple.dnsSettings.managed</string>\n"
        "<key>PayloadUUID</key>\n"
        "<string>8F3A2C10-4B6D-4E21-9A77-1C5D0E2B9401</string>\n"
        "<key>PayloadVersion</key>\n<integer>1</integer>\n"
        "</dict>\n</array>\n"
        "<key>PayloadDescription</key>\n"
        "<string>AdGuard DNS（広告ブロック）への暗号化DNSです。"
        "VPNではないのでAppNextVPNと併用できます。</string>\n"
        "<key>PayloadDisplayName</key>\n"
        "<string>AppNextDNS（AdGuard DNS）</string>\n"
        "<key>PayloadIdentifier</key>\n"
        "<string>com.d51youkun.appnext.dns.profile</string>\n"
        "<key>PayloadType</key>\n<string>Configuration</string>\n"
        "<key>PayloadUUID</key>\n"
        "<string>8F3A2C10-4B6D-4E21-9A77-1C5D0E2B9402</string>\n"
        "<key>PayloadVersion</key>\n<integer>1</integer>\n"
        "</dict>\n</plist>\n";
}

static BOOL SSViewTreeHasWelcomeText(UIView *view) {
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text ?: @"";
        if ([text containsString:@"AppNextStoreへようこそ"]
            || [text containsString:@"Welcome to"]
            || [text containsString:@"はじめるにはApple ID"]) {
            return YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (SSViewTreeHasWelcomeText(sub)) return YES;
    }
    return NO;
}

@interface UIViewController (AppNextVPNWizard)
- (void)hook_appnextVPN_viewDidAppear:(BOOL)animated;
- (void)appnextVPNWizardTapped:(id)sender;
@end

@implementation UIViewController (AppNextVPNWizard)

- (void)appnextVPNWizardTapped:(id)sender {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"AppNextVPN＋AppNextDNS（AdGuard併用）"
        message:@"①AppNextVPN.confを書き出して無料のWireGuardアプリで"
            "読み込み（＋→ファイルまたはアーカイブから作成）、"
            "AppNextVPNをオンにしてください。"
            "②AppNextDNSプロファイル（暗号化DNS）を入れると、"
            "VPNオン／オフどちらでもAdGuard DNSが効きます"
            "（設定→一般→VPNとデバイス管理でインストールし、"
            "DNSで選択。AdGuardアプリのローカルVPNは"
            "オフにしてください）。"
            "iOSはVPNを1つしか同時に使えないため、"
            "AdGuardのローカルVPNとは併用できません。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak UIViewController *weakSelf = self;
    void (^exportFile)(NSString *, NSString *) =
        ^(NSString *name, NSString *text) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [docs stringByAppendingPathComponent:name];
        [text writeToFile:path atomically:YES
                 encoding:NSUTF8StringEncoding error:nil];
        UIActivityViewController *share =
            [[UIActivityViewController alloc]
                initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                applicationActivities:nil];
        share.popoverPresentationController.sourceView =
            weakSelf.view;
        [weakSelf presentViewController:share
                               animated:YES completion:nil];
    };
    [sheet addAction:[UIAlertAction
        actionWithTitle:@"AppNextVPN.confを書き出す"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            exportFile(@"AppNextVPN.conf", SSAppNextVPNConfText());
        }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:@"AppNextDNSプロファイルを書き出す"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            exportFile(@"AppNextDNS.mobileconfig",
                       SSAppNextDNSProfileText());
        }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:@"閉じる"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)hook_appnextVPN_viewDidAppear:(BOOL)animated {
    [self hook_appnextVPN_viewDidAppear:animated];
    @try {
        if (!self.view.window) return;
        if ([self.view viewWithTag:0x41505650]) return;
        NSString *cls = NSStringFromClass(self.class);
        BOOL wizardClass = [cls containsString:@"Welcome"]
            || [cls containsString:@"Onboarding"]
            || [cls containsString:@"GetStarted"];
        if (!wizardClass && !SSViewTreeHasWelcomeText(self.view)) {
            return;
        }
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = 0x41505650;
        [button setTitle:@"AppNextVPNを設定（AdGuard併用）"
                forState:UIControlStateNormal];
        button.titleLabel.font =
            [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        button.backgroundColor =
            [UIColor colorWithRed:0 green:122.0 / 255.0 blue:1 alpha:0.12];
        button.layer.cornerRadius = 10;
        button.translatesAutoresizingMaskIntoConstraints = NO;
        [button addTarget:self
                   action:@selector(appnextVPNWizardTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.centerXAnchor
                constraintEqualToAnchor:self.view.centerXAnchor],
            [button.bottomAnchor
                constraintEqualToAnchor:
                    self.view.safeAreaLayoutGuide.bottomAnchor
                constant:-16],
            [button.heightAnchor constraintEqualToConstant:44],
            [button.widthAnchor
                constraintGreaterThanOrEqualToConstant:280],
        ]];
    } @catch (NSException *e) {
    }
}

@end

static void SSInstallAppNextVPNWizardHook(void) {
    swizzle(UIViewController.class,
            @selector(viewDidAppear:),
            @selector(hook_appnextVPN_viewDidAppear:));
}

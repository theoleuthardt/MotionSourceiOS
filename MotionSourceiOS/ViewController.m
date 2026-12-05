#import <CocoaAsyncSocket/GCDAsyncUdpSocket.h>
#import <CoreMotion/CoreMotion.h>
#import <ifaddrs.h>
#import <arpa/inet.h>

#import "ViewController.h"
#import "PacketHandler.h"

#define radtodeg(x) (x * 180.0 / M_PI)

#define CLIENT_TIMEOUT_MS 3000

typedef NS_ENUM(NSUInteger, MessageType)
{
    MessageTypeDSUCVersionReq = 0x100000,
    MessageTypeDSUSVersionRsp = 0x100000,
    MessageTypeDSUCListPorts = 0x100001,
    MessageTypeDSUSPortInfo = 0x100001,
    MessageTypeDSUCPadDataReq = 0x100002,
    MessageTypeDSUSPadDataRsp = 0x100002,
};

#define UPS_DEFAULTS_KEY @"updatesPerSec"

// Pad button bits as sent in the DSU pad data packet (same layout as DS4Windows).
// byte 0: DLeft DDown DRight DUp Options(+) R3 L3 Share(-)
// byte 1: Y(Square) B(Cross) A(Circle) X(Triangle) R1 L1 R2 L2
// byte 2: Home(PS), byte 3: Capture(touchpad click)
#define PAD(byteIdx, bit) (((byteIdx) << 8) | (bit))


// On-screen analog stick. Reports x/y as 0..255 with 128 centered and y=255 up.
@interface StickView : UIView
@property (nonatomic, copy) void (^onMove)(uint8_t x, uint8_t y);
@property (nonatomic, strong) UIView *knob;
@end

@implementation StickView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    self.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
    self.layer.cornerRadius = frame.size.width / 2;
    CGFloat k = frame.size.width * 0.4;
    _knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, k, k)];
    _knob.backgroundColor = [UIColor colorWithWhite:0.45 alpha:1];
    _knob.layer.cornerRadius = k / 2;
    _knob.userInteractionEnabled = NO;
    _knob.center = CGPointMake(frame.size.width / 2, frame.size.height / 2);
    [self addSubview:_knob];
    return self;
}

- (void)moveTo:(UITouch *)touch {
    CGFloat r = self.bounds.size.width / 2;
    CGPoint p = [touch locationInView:self];
    CGFloat dx = p.x - r, dy = p.y - r, d = hypot(dx, dy);
    if(d > r) {
        dx = dx * r / d;
        dy = dy * r / d;
    }
    _knob.center = CGPointMake(r + dx, r + dy);
    self.onMove((uint8_t)lround(127.5 + dx / r * 127.5), (uint8_t)lround(127.5 - dy / r * 127.5));
}

- (void)reset {
    _knob.center = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
    self.onMove(128, 128);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self moveTo:touches.anyObject]; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self moveTo:touches.anyObject]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self reset]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self reset]; }

@end


@interface ViewController () {
    // ** Networking **
    bool serverStarted;
    uint16_t port;
    NSUInteger packetCounter;
    NSData *lastAddress;
    NSTimeInterval lastReceiveTime;
    GCDAsyncUdpSocket *socket;
    
    // ** Gyroscope **
    CMMotionManager *motionManager;
    bool accelerometerEnabled;
    int updatesPerSec;
    UIDeviceOrientation orientation;

    // ** Controller **
    uint8_t padButtons[4];  // see PAD() above
    uint8_t leftStick[2], rightStick[2];
    UIView *controllerView;
}

@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    
    // ** Networking **
    
    serverStarted = false;
    port = 26760;
    packetCounter = 0;
    lastReceiveTime = 0;
    
    
    // ** Gyroscope **
    
    accelerometerEnabled = true;
    NSInteger savedUps = [[NSUserDefaults standardUserDefaults] integerForKey:UPS_DEFAULTS_KEY];
    [self setUpdatesPerSec:savedUps > 0 ? (int)savedUps : 100];


    // ** Controller **

    leftStick[0] = leftStick[1] = rightStick[0] = rightStick[1] = 128;

    // keep the screen on while the app is open (iOS may reset this when the app becomes inactive)
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
    }];

    
    // ** UI **
    
    _connectionIndicator.layer.cornerRadius = _connectionIndicator.bounds.size.width / 2;
    
    [_ipAddressLabel setText:[self getIPAddress]];
    [_portTextField setText:[NSString stringWithFormat:@"%d", port]];
    [_portTextField setDelegate:self];
    [_startstopServerButton setTitleColor:[UIColor systemGreenColor] forState:UIControlStateNormal];
    [_startstopServerButton setTitleColor:[UIColor lightGrayColor] forState:UIControlStateDisabled];
    [_startstopServerButton setTitleColor:[UIColor lightGrayColor] forState:UIControlStateHighlighted];
    
    for(UIButton *button in _orientationButtons) {
        if(button.tag == 0) { // only runs for the first (portrait) button
            [self changeOrientation:button];
        }
        [button.layer setCornerRadius:12.0f];
        [button.layer setBorderColor:[[UIColor systemBlueColor] CGColor]];
    }
    
    NSString *versionString = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *buildString = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
    NSString *versionBuildString = [NSString stringWithFormat:@"v%@ (%@)", versionString, buildString];
    [_versionLabel setText:versionBuildString];

    UIButton *controllerButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [controllerButton setTitle:@"🎮 Controller" forState:UIControlStateNormal];
    controllerButton.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    controllerButton.translatesAutoresizingMaskIntoConstraints = NO;
    [controllerButton addTarget:self action:@selector(showController) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:controllerButton];
    UIView *orientationStack = [_orientationButtons.firstObject superview];
    [NSLayoutConstraint activateConstraints:@[
        [controllerButton.topAnchor constraintEqualToAnchor:orientationStack.bottomAnchor constant:40],
        [controllerButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    ]];
}


// ** Controller overlay **

- (void)setPad:(NSInteger)tag pressed:(BOOL)pressed {
    uint8_t bit = tag & 0xFF;
    if(pressed)
        padButtons[tag >> 8] |= bit;
    else
        padButtons[tag >> 8] &= ~bit;
}

- (void)padDown:(UIButton *)button {
    [self setPad:button.tag pressed:YES];
    button.alpha = 0.5;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)padUp:(UIButton *)button {
    [self setPad:button.tag pressed:NO];
    button.alpha = 1;
}

- (UIButton *)addPadButton:(NSString *)title tag:(NSInteger)tag center:(CGPoint)center size:(CGSize)size round:(BOOL)round {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(0, 0, size.width, size.height);
    b.center = center;
    b.tag = tag;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    b.backgroundColor = [UIColor colorWithWhite:0.25 alpha:1];
    b.layer.cornerRadius = round ? MIN(size.width, size.height) / 2 : 10;
    [b addTarget:self action:@selector(padDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [b addTarget:self action:@selector(padUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchDragExit | UIControlEventTouchCancel];
    [controllerView addSubview:b];
    return b;
}

- (StickView *)addStickWithCenter:(CGPoint)center size:(CGFloat)size target:(uint8_t *)target {
    StickView *stick = [[StickView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    stick.center = center;
    stick.onMove = ^(uint8_t x, uint8_t y) {
        target[0] = x;
        target[1] = y;
    };
    [controllerView addSubview:stick];
    return stick;
}

// Portrait layout modeled on a Switch Pro Controller:
// shoulders on top, -/+ capture/home below, left stick + ABXY, then D-pad + right stick, L3/R3 at the bottom.
- (void)showController {
    if(!serverStarted)
        [self startServer];

    controllerView = [[UIView alloc] initWithFrame:self.view.bounds];
    controllerView.backgroundColor = [UIColor blackColor];
    controllerView.multipleTouchEnabled = YES;
    [self.view addSubview:controllerView];

    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    CGFloat w = safe.size.width, x0 = safe.origin.x, y = safe.origin.y + 10;
    CGFloat leftX = x0 + w / 4, rightX = x0 + w * 3 / 4;

    // shoulders: ZL L R ZR
    CGFloat sw = (w - 50) / 4;
    NSArray *shoulders = @[@[@"ZL", @(PAD(1, 0x01))], @[@"L", @(PAD(1, 0x04))], @[@"R", @(PAD(1, 0x08))], @[@"ZR", @(PAD(1, 0x02))]];
    for(int i = 0; i < 4; i++) {
        [self addPadButton:shoulders[i][0] tag:[shoulders[i][1] integerValue]
                    center:CGPointMake(x0 + 10 + sw / 2 + i * (sw + 10), y + 25) size:CGSizeMake(sw, 50) round:NO];
    }
    y += 50 + 16;

    // - capture | home +
    CGSize small = CGSizeMake(60, 44);
    [self addPadButton:@"−" tag:PAD(0, 0x01) center:CGPointMake(x0 + 10 + 30, y + 22) size:small round:YES];
    [self addPadButton:@"◉" tag:PAD(3, 0x01) center:CGPointMake(x0 + 10 + 30 + 70, y + 22) size:small round:YES];
    [self addPadButton:@"⌂" tag:PAD(2, 0x01) center:CGPointMake(x0 + w - 10 - 30 - 70, y + 22) size:small round:YES];
    [self addPadButton:@"+" tag:PAD(0, 0x08) center:CGPointMake(x0 + w - 10 - 30, y + 22) size:small round:YES];
    y += 44 + 24;

    CGFloat cluster = MIN(w / 2 - 20, 170);
    CGFloat b = cluster / 3;

    // left stick | ABXY diamond
    CGFloat cy = y + cluster / 2;
    [self addStickWithCenter:CGPointMake(leftX, cy) size:cluster * 0.9 target:leftStick];
    [self addPadButton:@"X" tag:PAD(1, 0x10) center:CGPointMake(rightX, cy - b) size:CGSizeMake(b, b) round:YES];
    [self addPadButton:@"A" tag:PAD(1, 0x20) center:CGPointMake(rightX + b, cy) size:CGSizeMake(b, b) round:YES];
    [self addPadButton:@"B" tag:PAD(1, 0x40) center:CGPointMake(rightX, cy + b) size:CGSizeMake(b, b) round:YES];
    [self addPadButton:@"Y" tag:PAD(1, 0x80) center:CGPointMake(rightX - b, cy) size:CGSizeMake(b, b) round:YES];
    y += cluster + 30;

    // D-pad | right stick
    cy = y + cluster / 2;
    [self addPadButton:@"▲" tag:PAD(0, 0x10) center:CGPointMake(leftX, cy - b) size:CGSizeMake(b, b) round:NO];
    [self addPadButton:@"▶" tag:PAD(0, 0x20) center:CGPointMake(leftX + b, cy) size:CGSizeMake(b, b) round:NO];
    [self addPadButton:@"▼" tag:PAD(0, 0x40) center:CGPointMake(leftX, cy + b) size:CGSizeMake(b, b) round:NO];
    [self addPadButton:@"◀" tag:PAD(0, 0x80) center:CGPointMake(leftX - b, cy) size:CGSizeMake(b, b) round:NO];
    [self addStickWithCenter:CGPointMake(rightX, cy) size:cluster * 0.9 target:rightStick];
    y += cluster + 24;

    // L3 | close | R3
    [self addPadButton:@"L3" tag:PAD(0, 0x02) center:CGPointMake(leftX, y + 22) size:small round:YES];
    [self addPadButton:@"R3" tag:PAD(0, 0x04) center:CGPointMake(rightX, y + 22) size:small round:YES];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"⚙︎ Settings" forState:UIControlStateNormal];
    [close sizeToFit];
    close.center = CGPointMake(x0 + w / 2, y + 22);
    [close addTarget:self action:@selector(hideController) forControlEvents:UIControlEventTouchUpInside];
    [controllerView addSubview:close];
}

- (void)hideController {
    [controllerView removeFromSuperview];
    controllerView = nil;
    memset(padButtons, 0, sizeof(padButtons));
    leftStick[0] = leftStick[1] = rightStick[0] = rightStick[1] = 128;
}


- (void)updateLastAddress:(NSData *)address {
    lastAddress = address;
    _connectionIndicator.backgroundColor = address ? [UIColor systemGreenColor] : [UIColor systemRedColor];
}


- (void)setUpdatesPerSec:(int)ups {
    [_updateIntervalSlider setValue:ups];
    [_updateIntervalTextField setText:[NSString stringWithFormat:@"%d", ups]];
    updatesPerSec = ups;
    [[NSUserDefaults standardUserDefaults] setInteger:ups forKey:UPS_DEFAULTS_KEY];
    if(motionManager)
        [motionManager setDeviceMotionUpdateInterval:(1.0 / updatesPerSec)];
}


- (void)startGyroUpdates {
    [self stopGyroUpdates];
    
    if(!motionManager) {
        motionManager = [[CMMotionManager alloc] init];
        [motionManager setDeviceMotionUpdateInterval:(1.0 / updatesPerSec)];
    }
    
    __weak id weakSelf = self;
    [motionManager startDeviceMotionUpdatesToQueue:[NSOperationQueue currentQueue] withHandler:^(CMDeviceMotion * _Nullable motion, NSError * _Nullable error) {
        if(CACurrentMediaTime() > lastReceiveTime + (CLIENT_TIMEOUT_MS / 1000)) {
            NSLog(@"Client disconnected.");
            [weakSelf updateLastAddress:nil];
            [weakSelf stopGyroUpdates];
            return;
        }
        [weakSelf handleMotionUpdate:motion withError:error];
    }];
}

- (void)stopGyroUpdates {
    if(motionManager)
        [motionManager stopDeviceMotionUpdates];
}

- (void)startServer {
    if(serverStarted) {
        NSLog(@"Cannot start server because a server is already running. This should not happen.");
        return;
    }
    
    socket = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    
    NSError *error = nil;
    
    if(![socket bindToPort:port error:&error]) {
        NSString *errorString = [NSString stringWithFormat:@"Error starting server (bind): %@", error];
        NSLog(@"%@", errorString);
        [self displayErrorWithMessage:errorString];
        
        return;
    }
    if(![socket beginReceiving:&error]) {
        [socket close];
        
        NSString *errorString = [NSString stringWithFormat:@"Error starting server (beginRecv): %@", error];
        NSLog(@"%@", errorString);
        [self displayErrorWithMessage:errorString];
        
        return;
    }
    
    [_startstopServerButton setTitleColor:[UIColor redColor] forState:UIControlStateNormal];
    [_startstopServerButton setTitle:@"Stop Server" forState:UIControlStateNormal];
    NSLog(@"UDP server started on address %@, port %hu", [socket localHost], [socket localPort]);
    serverStarted = true;
}

- (void)stopServer {
    if(!serverStarted) {
        NSLog(@"Cannot stop server because it's not started. This should not happen.");
        return;
    }
    
    NSLog(@"Stopping server..");
    [socket close];
    [self updateLastAddress:nil];
    [self stopGyroUpdates];
    [_startstopServerButton setEnabled:false];
    // button waits for delegate method udpSocketDidClose:withError: to be called
}

- (IBAction)startstopServer {
    if(serverStarted) {
        [self stopServer];
    } else {
        [self startServer];
    }
}

- (IBAction)setPortPressed:(id)sender {
    if([_portTextField hasText]
       && [[_portTextField text] intValue] >= 1024
       && [[_portTextField text] intValue] <= 65535) {
        int intValue = [[_portTextField text] intValue];
        port = intValue;
        
        [_startstopServerButton setEnabled:true];
        [self.view endEditing:true];
        [self stopServer];
    } else {
        NSString *errorMessage = [NSString stringWithFormat:@"The port must be in the range %d-%d", 1024, 65535];
        [self displayErrorWithMessage:errorMessage];
    }
}

// only updates textfield value
- (IBAction)intervalSliderChanged:(id)sender {
    int intValue = (int)_updateIntervalSlider.value;
    NSString *valueText = [NSString stringWithFormat:@"%d", intValue];
    [_updateIntervalTextField setText:valueText];
}

// updates textfield & slider values and changes update interval internally
- (IBAction)setIntervalPressed:(id)sender {
    if([_updateIntervalTextField hasText]
       && [[_updateIntervalTextField text] intValue] >= _updateIntervalSlider.minimumValue
       && [[_updateIntervalTextField text] intValue] <= _updateIntervalSlider.maximumValue) {
        int intValue = [[_updateIntervalTextField text] intValue];
        [self setUpdatesPerSec:intValue];
        [self.view endEditing:true];
    } else {
        NSString *errorMessage = [NSString stringWithFormat:@"The update interval must be in the range %d-%d", (int)_updateIntervalSlider.minimumValue, (int)_updateIntervalSlider.maximumValue];
        [self displayErrorWithMessage:errorMessage];
    }
}

- (IBAction)changeOrientation:(UIButton *)sender {
    for(UIButton *button in _orientationButtons) {
        if(button == sender)
            [button.layer setBorderWidth:3.0f];
        else
            [button.layer setBorderWidth:0.0f];
    }
    switch(sender.tag) {
        case 0:
            orientation = UIDeviceOrientationPortrait;
            break;
        case 1:
            orientation = UIDeviceOrientationLandscapeRight;
            break;
        case 2:
            orientation = UIDeviceOrientationPortraitUpsideDown;
            break;
        case 3:
            orientation = UIDeviceOrientationLandscapeLeft;
            break;
    }
}


- (void)displayInfoSheetWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:true completion:nil];
}


- (void)displayErrorWithMessage:(NSString *)message {
    UIAlertController *controller = [UIAlertController alertControllerWithTitle:@"Error" message:message preferredStyle:UIAlertControllerStyleAlert];
    [controller addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:controller animated:true completion:nil];
}


- (IBAction)enableAccelerometerSwitch:(UISwitch *)sender {
    accelerometerEnabled = sender.isOn;
}


- (IBAction)accelerometerInfoPressed:(UIButton *)sender {
    [self displayInfoSheetWithTitle:@"Accelerometer Usage" message:@"This generally helps counteract gyroscope drift. Some applications require accelerometer data to be provided."];
}


- (IBAction)aboutPressed:(id)sender {
    [self displayInfoSheetWithTitle:@"About" message:[NSString stringWithFormat:@"MotionSourceiOS %@\n\nSource code: https://github.com/shiftinv/MotionSourceiOS\n\nIcon courtesy of https://iconpacks.net", _versionLabel.text]];
}


- (void)textFieldDidBeginEditing:(UITextField *)textField {
    [_startstopServerButton setEnabled:false];
}


- (void)udpSocketDidClose:(GCDAsyncUdpSocket *)sock withError:(NSError *)error {
    [_startstopServerButton setEnabled:true];
    [_startstopServerButton setTitleColor:[UIColor greenColor] forState:UIControlStateNormal];
    [_startstopServerButton setTitle:@"Start Server" forState:UIControlStateNormal];
    NSLog(@"Stopped UDP server");
    socket = nil;
    serverStarted = false;
}

- (void)handleMotionUpdate:(CMDeviceMotion *)motionData withError:(NSError *)error {
    if(lastAddress == nil || error != nil)
        return;
    
    uint8_t outputData[84] = {0};
    uint8_t *outPtr = outputData;
    *(uint32_t *)(outPtr) = MessageTypeDSUSPadDataRsp;
    outPtr += 4;
    
    *outPtr = 0;  // PadId (0)
    outPtr++;
    *outPtr = 2;  // PadState (Connected)
    outPtr++;
    *outPtr = 2;  // Model (DS4)
    outPtr++;
    *outPtr = 2;  // ConnectionType (Bluetooth)
    outPtr++;
    
    *(uint16_t *)(outPtr) = 0xab12;
    outPtr += 2;
    *(uint16_t *)(outPtr) = 0xcd34;
    outPtr += 2;
    *(uint16_t *)(outPtr) = 0xef56;
    outPtr += 2;
    
    *outPtr = 5;  // BatteryStatus (Full)
    outPtr++;
    *outPtr = 1;
    outPtr++;
    
    *(uint32_t *)(outPtr) = (uint32_t)packetCounter++;
    outPtr += 4;
    
    memcpy(outPtr, padButtons, 4);  // buttons 1, buttons 2, PS (Home), TouchButton (Capture)
    outPtr += 4;

    *outPtr++ = leftStick[0];
    *outPtr++ = leftStick[1];
    *outPtr++ = rightStick[0];
    *outPtr++ = 255 - rightStick[1];  // yuzu-based emulators read the right stick Y axis inverted

    // analog pressure: DLeft DDown DRight DUp, then Y B A X R1 L1 R2 L2 (same bit order as the bitmasks)
    for(int i = 0; i < 4; i++)
        *outPtr++ = (padButtons[0] & (0x80 >> i)) ? 255 : 0;
    for(int i = 0; i < 8; i++)
        *outPtr++ = (padButtons[1] & (0x80 >> i)) ? 255 : 0;
    
    memset(outPtr, 0, 12); // touchpad
    outPtr += 12;
    
    uint64_t timestampUS = motionData.timestamp * pow(10, 6);
    *(uint64_t *)(outPtr) = timestampUS;
    outPtr += 8;
    
    CMAcceleration acc = motionData.userAcceleration;
    acc.x += motionData.gravity.x;
    acc.y += motionData.gravity.y;
    acc.z += motionData.gravity.z;
    CMRotationRate gyro = motionData.rotationRate;
    
    float accelX, accelY, accelZ;
    float gyroX, gyroY, gyroZ;
    switch(orientation) {
        case UIDeviceOrientationPortrait:
            accelX = acc.x;
            accelY = acc.z;
            accelZ = -acc.y;
            gyroX = gyro.x;
            gyroY = -gyro.z;
            gyroZ = gyro.y;
            break;
        case UIDeviceOrientationLandscapeRight:
            accelX = acc.y;
            accelY = acc.z;
            accelZ = acc.x;
            gyroX = gyro.y;
            gyroY = -gyro.z;
            gyroZ = -gyro.x;
            break;
        case UIDeviceOrientationPortraitUpsideDown:
            accelX = -acc.x;
            accelY = acc.z;
            accelZ = acc.y;
            gyroX = -gyro.x;
            gyroY = -gyro.z;
            gyroZ = -gyro.y;
            break;
        case UIDeviceOrientationLandscapeLeft:
            accelX = -acc.y;
            accelY = acc.z;
            accelZ = -acc.x;
            gyroX = -gyro.y;
            gyroY = -gyro.z;
            gyroZ = gyro.x;
            break;
        default:    // just to silence xcode warnings, this should never run
            return;
    }
    
    // accelerometer
    if (!accelerometerEnabled) {
        accelX = accelY = accelZ = 0;
    }
    
    *(uint32_t *)(outPtr) = *(uint32_t *)&accelX;
    outPtr += 4;
    *(uint32_t *)(outPtr) = *(uint32_t *)&accelY;
    outPtr += 4;
    *(uint32_t *)(outPtr) = *(uint32_t *)&accelZ;
    outPtr += 4;
    
    // gyro
    gyroX = radtodeg(gyroX);
    gyroY = radtodeg(gyroY);
    gyroZ = radtodeg(gyroZ);
    
    *(uint32_t *)(outPtr) = *(uint32_t *)&gyroX;
    outPtr += 4;
    *(uint32_t *)(outPtr) = *(uint32_t *)&gyroY;
    outPtr += 4;
    *(uint32_t *)(outPtr) = *(uint32_t *)&gyroZ;
    outPtr += 4;
    
    
    [PacketHandler sendPacket:[NSData dataWithBytes:outputData length:sizeof(outputData)] toAddress:lastAddress fromSocket:socket];
}


- (void)udpSocket:(GCDAsyncUdpSocket *)sock didReceiveData:(NSData *)data fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    bool newClient = !lastAddress;
    [self updateLastAddress:address];
    lastReceiveTime = CACurrentMediaTime();
    if(newClient) {
        [self startGyroUpdates];
        
        NSString *client;
        uint16_t clientPort;
        [GCDAsyncUdpSocket getHost:&client port:&clientPort fromAddress:address];
        NSLog(@"New client: %@:%d", client, clientPort);
    }
    
    const unsigned char *bufPtr = [data bytes];
    
    if(strncmp((const char *)bufPtr, "DSUC", 4) != 0)
        return;
    bufPtr += 4;
    
    uint16_t protocolVer = *(uint16_t *)(bufPtr);
    bufPtr += 2;
    
    uint16_t packetSize = *(uint16_t *)(bufPtr);
    bufPtr += 2;
    
    uint32_t crcValue = *(uint32_t *)(bufPtr); //TODO: verify crc
    bufPtr += 4;
    
    uint32_t clientID = *(uint32_t *)(bufPtr);
    bufPtr += 4;
    
    MessageType messageType = *(uint32_t *)(bufPtr);
    bufPtr += 4;
    
    if(messageType == MessageTypeDSUCVersionReq) {
        //NSLog(@"messageType: DSUC_VersionReq");
        
        uint8_t outputData[8];
        uint8_t *outPtr = outputData;
        *(uint32_t *)(outPtr) = MessageTypeDSUSVersionRsp;
        outPtr += 4;
        *(uint16_t *)(outPtr) = (uint16_t)1001;
        outPtr += 2;
        *(uint16_t *)(outPtr) = (uint16_t)0;
        outPtr += 2;
        
        [PacketHandler sendPacket:[NSData dataWithBytes:outputData length:sizeof(outputData)] toAddress:address fromSocket:socket];
    } else if(messageType == MessageTypeDSUCListPorts) {
        //NSLog(@"messageType: DSUC_ListPorts");
        
        int numPadRequests = *(uint32_t *)(bufPtr);
        bufPtr += 4;
        
        uint8_t outputData[16];
        uint8_t *outPtr = outputData;
        *(uint32_t *)(outPtr) = MessageTypeDSUSPortInfo;
        outPtr += 4;
        
        *outPtr = 0;  // PadId (0)
        outPtr++;
        *outPtr = 2;  // PadState (Connected)
        outPtr++;
        *outPtr = 2;  // Model (DS4)
        outPtr++;
        *outPtr = 2;  // ConnectionType (Bluetooth)
        outPtr++;
        
        *(uint16_t *)(outPtr) = 0xab12;
        outPtr += 2;
        *(uint16_t *)(outPtr) = 0xcd34;
        outPtr += 2;
        *(uint16_t *)(outPtr) = 0xef56;
        outPtr += 2;
        
        *outPtr = 5;  // BatteryStatus (Full)
        outPtr++;
        *outPtr = 0;
        outPtr++;
        
        [PacketHandler sendPacket:[NSData dataWithBytes:outputData length:sizeof(outputData)] toAddress:address fromSocket:socket];
        
        /**(uint32_t *)(outputData)    = 0x00100001;
         *(uint32_t *)(outputData+4)  = 0x00000001;
         *(uint32_t *)(outputData+8)  = 0x00000000;
         *(uint32_t *)(outputData+12) = 0x00000000;
         sendPacket(udp.remoteIP(), udp.remotePort(), outputData, sizeof(outputData));
         *(uint32_t *)(outputData)    = 0x00100001;
         *(uint32_t *)(outputData+4)  = 0x00000002;
         *(uint32_t *)(outputData+8)  = 0x00000000;
         *(uint32_t *)(outputData+12) = 0x00000000;
         sendPacket(udp.remoteIP(), udp.remotePort(), outputData, sizeof(outputData));
         *(uint32_t *)(outputData)    = 0x00100001;
         *(uint32_t *)(outputData+4)  = 0x00000003;
         *(uint32_t *)(outputData+8)  = 0x00000000;
         *(uint32_t *)(outputData+12) = 0x00000000;
         sendPacket(udp.remoteIP(), udp.remotePort(), outputData, sizeof(outputData));*/
    } else if(messageType == MessageTypeDSUCPadDataReq) {
        //NSLog(@"messageType: DSUC_PadDataReq");
        
        uint8_t regFlags = *bufPtr;
        bufPtr++;
        uint8_t idToReg = *bufPtr;
        bufPtr++;
        
        /*CMGyroData *gyroData = motionManager.gyroData;
        if(gyroData != nil)
            [self handleGyroUpdate:gyroData withError:nil];*/
    }
}

- (NSString *)getIPAddress {
    NSString *address = nil;
    struct ifaddrs *interfaces = NULL;
    struct ifaddrs *temp_addr = NULL;
    int success = 0;
    success = getifaddrs(&interfaces);
    if (success == 0) {
        temp_addr = interfaces;
        while(temp_addr != NULL) {
            if(temp_addr->ifa_addr->sa_family == AF_INET) {
                if([[NSString stringWithUTF8String:temp_addr->ifa_name] isEqualToString:@"en0"]) {
                    address = [NSString stringWithUTF8String:inet_ntoa(((struct sockaddr_in *)temp_addr->ifa_addr)->sin_addr)];
                }
            }
            temp_addr = temp_addr->ifa_next;
        }
    }
    freeifaddrs(interfaces);
    return address;
}


@end

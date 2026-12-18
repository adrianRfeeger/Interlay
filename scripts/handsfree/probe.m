// Developer-only Bluetooth Hands-Free Profile probe. No dial, answer, or record operations.
#import <CoreBluetooth/CoreBluetooth.h>
#import <CoreAudio/CoreAudio.h>
#import <IOBluetooth/IOBluetooth.h>
#import <signal.h>

static volatile sig_atomic_t interrupted;
static void stopProbe(int signalNumber) { interrupted = 1; }
static double now(void) { return NSProcessInfo.processInfo.systemUptime; }
static void pump(void) {
    @autoreleasepool {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

static BOOL builtIn(AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress property = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioDeviceID device = 0;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &property, 0, NULL, &size, &device)) return NO;
    property.mSelector = kAudioDevicePropertyTransportType;
    UInt32 transport = 0;
    return !AudioObjectGetPropertyData(device, &property, 0, NULL, &size, &transport)
        && transport == kAudioDeviceTransportTypeBuiltIn;
}

static IOBluetoothSDPUUID *gateway(void) { return [IOBluetoothSDPUUID uuid16:0x111f]; }

@interface Probe : NSObject <IOBluetoothHandsFreeDeviceDelegate, CBCentralManagerDelegate>
@property (nonatomic, strong) CBCentralManager *radio;
@property (atomic) BOOL ready;
@property (atomic, strong) NSNumber *discovery;
@property (atomic, strong) NSNumber *connection;
@property (atomic, strong) NSNumber *audio;
@property (atomic) BOOL disconnected;
@property (atomic) BOOL audioClosed;
@end
@implementation Probe
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    self.ready = central.state == CBManagerStatePoweredOn;
}
- (void)sdpQueryComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    self.discovery = @(status);
}
- (void)handsFree:(IOBluetoothHandsFree *)device connected:(NSNumber *)status {
    self.connection = status;
}
- (void)handsFree:(IOBluetoothHandsFree *)device disconnected:(NSNumber *)status {
    self.disconnected = YES;
}
- (void)handsFree:(IOBluetoothHandsFree *)device scoConnectionOpened:(NSNumber *)status {
    self.audio = status;
}
- (void)handsFree:(IOBluetoothHandsFree *)device scoConnectionClosed:(NSNumber *)status {
    self.audioClosed = YES;
}
@end

static BOOL canTransfer(int active, int setup, int held, BOOL existingAudio) {
    return active == 1 && setup == 0 && held == 0 && !existingAudio;
}

static int run(NSString *name, NSString *mode) {
    if (CBManager.authorization != CBManagerAuthorizationAllowedAlways) {
        puts("Bluetooth access unavailable for this process."); return 2;
    }
    NSMutableDictionary *matches = [NSMutableDictionary dictionary];
    for (IOBluetoothDevice *phone in IOBluetoothDevice.pairedDevices) {
        if (phone.isPaired && phone.addressString.length && [phone.name isEqualToString:name])
            matches[phone.addressString] = phone;
    }
    if (matches.count != 1) { puts("Expected one distinct paired address with that exact name."); return 3; }
    IOBluetoothDevice *phone = matches.allValues.firstObject;
    Probe *probe = [Probe new];
    // IOBluetooth creates its CoreBluetooth coordinator asynchronously. Opening
    // RFCOMM before the first powered-on event can silently drop the request.
    probe.radio = [[CBCentralManager alloc] initWithDelegate:probe queue:nil
        options:@{CBCentralManagerOptionShowPowerAlertKey: @NO}];
    double startup = now() + 5;
    while (!probe.ready && now() < startup && !interrupted) pump();
    if (interrupted) return 130;
    if (!probe.ready) { puts("Bluetooth radio unavailable."); return 2; }
    puts("Checking the paired phone for a hands-free audio gateway…");
    double deadline;
    // macOS can publish the SDP record without delivering sdpQueryComplete.
    // A cached record alone is never evidence of a working service connection.
    if (phone.isConnected && [phone getServiceRecordForUUID:gateway()]) {
        puts("Gateway listed on connected device (cached SDP).");
    } else {
        IOReturn result = [phone performSDPQuery:probe uuids:@[gateway()]];
        if (result) { printf("Discovery could not start (%x).\n", result); return 4; }
        deadline = now() + 50;
        while (!interrupted && !probe.discovery && now() < deadline) {
            pump();
            if (phone.isConnected && [phone getServiceRecordForUUID:gateway()]) break;
        }
        if (interrupted) return 130;
        if (probe.discovery.intValue) { printf("Discovery failed (%x).\n", probe.discovery.intValue); return 4; }
        if (!probe.discovery && !(phone.isConnected && [phone getServiceRecordForUUID:gateway()])) {
            puts("Discovery timed out. No capability conclusion."); return 4;
        }
        if (![phone getServiceRecordForUUID:gateway()]) { puts("No gateway advertised to this Mac."); return 5; }
        puts(probe.discovery ? "Gateway discovered." : "Gateway listed without SDP completion.");
    }
    if ([mode isEqual:@"discover"]) return 0;
    IOBluetoothHandsFreeDevice *hf = [[IOBluetoothHandsFreeDevice alloc] initWithDevice:phone delegate:probe];
    if (!hf || hf.isConnected || hf.isSCOConnected) { puts("Hands-free session unavailable or already in use."); return 6; }
    BOOL requested = NO;
    @try {
        [hf connect];
        deadline = now() + 20;
        while (!interrupted && !probe.connection && !probe.disconnected && now() < deadline) pump();
        if (interrupted) return 130;
        if (!probe.connection || probe.connection.intValue || probe.disconnected || !hf.isConnected) {
            printf("Hands-free connection failed (%s).\n", probe.connection ? probe.connection.stringValue.UTF8String : "no acknowledgement");
            return 6;
        }
        puts("Hands-free service connected.");
        if ([mode isEqual:@"connect"]) return 0;
        if (!builtIn(kAudioHardwarePropertyDefaultInputDevice) || !builtIn(kAudioHardwarePropertyDefaultOutputDevice)) {
            puts("Select built-in input and output before testing."); return 7;
        }
        if (!canTransfer([hf indicator:IOBluetoothHandsFreeIndicatorCall],
                         [hf indicator:IOBluetoothHandsFreeIndicatorCallSetup],
                         [hf indicator:IOBluetoothHandsFreeIndicatorCallHeld], hf.isSCOConnected)) {
            puts("Requires one active call with no pending or held calls and no existing SCO link."); return 7;
        }
        requested = YES;
        [hf transferAudioToComputer];
        deadline = now() + 10;
        while (!interrupted && !probe.audio && !hf.isSCOConnected && !probe.disconnected && !probe.audioClosed && now() < deadline) pump();
        if (interrupted) return 130;
        if (probe.audio.intValue || !hf.isSCOConnected || probe.disconnected || probe.audioClosed) {
            puts("No confirmed Bluetooth voice link."); return 8;
        }
        puts("Voice link open for 30 seconds. Check both directions. Ctrl-C returns audio early.");
        deadline = now() + 30;
        while (!interrupted && now() < deadline) {
            if (probe.disconnected || probe.audioClosed || !hf.isSCOConnected ||
                [hf indicator:IOBluetoothHandsFreeIndicatorCall] != 1 ||
                [hf indicator:IOBluetoothHandsFreeIndicatorCallSetup] != 0 ||
                [hf indicator:IOBluetoothHandsFreeIndicatorCallHeld] != 0) {
                puts("Call or audio state changed. Stopping."); return 9;
            }
            pump();
        }
        puts("Voice link test ended. Audibility requires human confirmation.");
        return interrupted ? 130 : 0;
    } @finally {
        if (requested && hf.isConnected) {
            [hf transferAudioToPhone];
            deadline = now() + 3;
            while (hf.isSCOConnected && now() < deadline) pump();
            if (hf.isSCOConnected) puts("Return unconfirmed. Check the phone’s audio selector.");
        }
        [hf disconnect];
        deadline = now() + 2;
        while (hf.isConnected && now() < deadline) pump();
        hf.delegate = nil;
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        if (argc == 2 && !strcmp(argv[1], "self-test")) {
            for (int i = 0; i < 16; i++)
                if (canTransfer(i & 1, i & 2, i & 4, i & 8) != (i == 1)) return 1;
            if (![IOBluetoothHandsFreeDevice instancesRespondToSelector:@selector(transferAudioToPhone)]
                || ![IOBluetoothHandsFreeDevice instancesRespondToSelector:@selector(transferAudioToComputer)]) return 1;
            puts("Transfer guards and framework availability passed."); return 0;
        }
        if (argc != 3 || ![@[@"discover", @"connect", @"audio"] containsObject:@(argv[1])] || !strlen(argv[2])) {
            puts("Usage: probe discover|connect|audio 'exact paired phone name'"); return 64;
        }
        signal(SIGINT, stopProbe);
        signal(SIGTERM, stopProbe);
        return run(@(argv[2]), @(argv[1]));
    }
}

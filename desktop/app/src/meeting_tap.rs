//! The audio of one app on macOS, through a Core Audio process tap (`CATapDescription`, macOS 14.2 and later). A tap sits on the app's
//! output and mixes it down, a private aggregate device carries the tap, and an I/O callback reads its buffers. The samples are
//! resampled to 16 kHz mono 16-bit and sent over a channel, as `voice_io::Mic` does for the microphone.
//!
//! The tap exists only while a recording runs: `Tap::start` creates it and `Drop` destroys it. Nothing here polls. The first use asks
//! for the system audio capture permission (`NSAudioCaptureUsageDescription` in the app's Info.plist).

use std::ffi::c_void;
use std::sync::mpsc::{channel, Receiver, Sender};

use core_foundation::array::CFArray;
use core_foundation::base::{CFType, TCFType};
use core_foundation::boolean::CFBoolean;
use core_foundation::dictionary::CFDictionary;
use core_foundation::string::{CFString, CFStringRef};
use ironpet_shell_core::voice::{to_i16, Resampler, SAMPLE_RATE};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{class, msg_send};
use objc2_foundation::NSString;

use crate::voice_io::MicEvent;

type OsStatus = i32;
type ObjectId = u32;

#[repr(C)]
struct PropertyAddress {
    selector: u32,
    scope: u32,
    element: u32,
}

#[repr(C)]
struct AudioBuffer {
    channels: u32,
    bytes: u32,
    data: *mut c_void,
}

#[repr(C)]
struct AudioBufferList {
    count: u32,
    buffers: [AudioBuffer; 1],
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct StreamFormat {
    rate: f64,
    id: u32,
    flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels: u32,
    bits: u32,
    reserved: u32,
}

type IoProc = extern "C" fn(ObjectId, *const c_void, *const AudioBufferList, *const c_void, *mut AudioBufferList, *const c_void, *mut c_void) -> OsStatus;

#[link(name = "CoreAudio", kind = "framework")]
extern "C" {
    fn AudioHardwareCreateProcessTap(description: *mut AnyObject, tap: *mut ObjectId) -> OsStatus;
    fn AudioHardwareDestroyProcessTap(tap: ObjectId) -> OsStatus;
    fn AudioHardwareCreateAggregateDevice(description: *const c_void, device: *mut ObjectId) -> OsStatus;
    fn AudioHardwareDestroyAggregateDevice(device: ObjectId) -> OsStatus;
    fn AudioObjectGetPropertyDataSize(object: ObjectId, address: *const PropertyAddress, qualifier_size: u32, qualifier: *const c_void, size: *mut u32) -> OsStatus;
    fn AudioObjectGetPropertyData(object: ObjectId, address: *const PropertyAddress, qualifier_size: u32, qualifier: *const c_void, size: *mut u32, data: *mut c_void) -> OsStatus;
    fn AudioDeviceCreateIOProcID(device: ObjectId, proc_: IoProc, client: *mut c_void, id: *mut *mut c_void) -> OsStatus;
    fn AudioDeviceDestroyIOProcID(device: ObjectId, id: *mut c_void) -> OsStatus;
    fn AudioDeviceStart(device: ObjectId, id: *mut c_void) -> OsStatus;
    fn AudioDeviceStop(device: ObjectId, id: *mut c_void) -> OsStatus;
}

const SYSTEM: ObjectId = 1;
const GLOBAL: u32 = u32::from_be_bytes(*b"glob");
const MAIN: u32 = 0;

fn address(selector: &[u8; 4]) -> PropertyAddress {
    PropertyAddress { selector: u32::from_be_bytes(*selector), scope: GLOBAL, element: MAIN }
}

/// An app that has a Core Audio process object: its bundle id and the ids of its processes (helpers included).
#[derive(Debug, Clone, PartialEq)]
pub struct AudioProcess {
    pub bundle_id: String,
    pub object: ObjectId,
    pub outputting: bool,
}

fn read<T: Default + Copy>(object: ObjectId, selector: &[u8; 4]) -> Option<T> {
    let mut value = T::default();
    let mut size = std::mem::size_of::<T>() as u32;
    let a = address(selector);
    // SAFETY: `value` is `size` bytes and lives through the call.
    let status = unsafe { AudioObjectGetPropertyData(object, &a, 0, std::ptr::null(), &mut size, (&mut value as *mut T).cast()) };
    (status == 0).then_some(value)
}

fn read_string(object: ObjectId, selector: &[u8; 4]) -> Option<String> {
    let mut raw: CFStringRef = std::ptr::null();
    let mut size = std::mem::size_of::<CFStringRef>() as u32;
    let a = address(selector);
    // SAFETY: Core Audio writes one owned CFStringRef.
    let status = unsafe { AudioObjectGetPropertyData(object, &a, 0, std::ptr::null(), &mut size, (&mut raw as *mut CFStringRef).cast()) };
    if status != 0 || raw.is_null() {
        return None;
    }
    // SAFETY: the property follows the create rule, so the string is ours to release.
    Some(unsafe { CFString::wrap_under_create_rule(raw) }.to_string())
}

/// The apps Core Audio knows now.
pub fn processes() -> Vec<AudioProcess> {
    let a = address(b"prs#");
    let mut size = 0u32;
    // SAFETY: plain property reads into buffers of the size Core Audio gave.
    unsafe {
        if AudioObjectGetPropertyDataSize(SYSTEM, &a, 0, std::ptr::null(), &mut size) != 0 || size == 0 {
            return Vec::new();
        }
        let mut ids = vec![0 as ObjectId; size as usize / 4];
        if AudioObjectGetPropertyData(SYSTEM, &a, 0, std::ptr::null(), &mut size, ids.as_mut_ptr().cast()) != 0 {
            return Vec::new();
        }
        ids.truncate(size as usize / 4);
        ids.into_iter()
            .filter_map(|object| {
                let bundle_id = read_string(object, b"pbid")?;
                let outputting = read::<u32>(object, b"piro").unwrap_or(0) != 0;
                Some(AudioProcess { bundle_id, object, outputting })
            })
            .collect()
    }
}

/// The audio of an app, or of every app.
pub enum Source {
    /// The processes of the app with this bundle id (and its helpers: `<id>.helper...`).
    App(String),
    AllSystemAudio,
}

/// A running tap. Dropping it stops the tap and removes the devices.
pub struct Tap {
    tap: ObjectId,
    device: ObjectId,
    proc_id: *mut c_void,
    sink: *mut Sink,
}

// SAFETY: the raw pointers belong to this value alone. Core Audio calls the callback on its own thread with `sink`, which only holds a
// channel sender and a resampler behind the callback's exclusive use.
unsafe impl Send for Tap {}

struct Sink {
    tx: Sender<MicEvent>,
    resampler: Resampler,
    channels: usize,
}

extern "C" fn callback(
    _device: ObjectId,
    _now: *const c_void,
    input: *const AudioBufferList,
    _input_time: *const c_void,
    _output: *mut AudioBufferList,
    _output_time: *const c_void,
    client: *mut c_void,
) -> OsStatus {
    // SAFETY: `client` is the `Sink` made in `Tap::start`, alive until the proc is destroyed, and Core Audio does not call twice at once.
    let sink = unsafe { &mut *(client as *mut Sink) };
    if input.is_null() {
        return 0;
    }
    // SAFETY: Core Audio gives a valid list for the duration of the call.
    let list = unsafe { &*input };
    if list.count == 0 || list.buffers[0].data.is_null() {
        return 0;
    }
    let buffer = &list.buffers[0];
    let floats = unsafe { std::slice::from_raw_parts(buffer.data as *const f32, buffer.bytes as usize / 4) };
    let _ = sink.channels;
    let samples = to_i16(&sink.resampler.process(floats));
    if !samples.is_empty() {
        let _ = sink.tx.send(MicEvent::Samples(samples));
    }
    0
}

impl Tap {
    /// Starts the tap. The receiver gets 16 kHz mono samples until the `Tap` is dropped.
    pub fn start(source: Source) -> Result<(Self, Receiver<MicEvent>), String> {
        let denied = "ironpet cannot record the app's audio. Allow it under System Settings, Privacy and Security, Screen & System Audio Recording, then try again.";
        let ids: Vec<ObjectId> = match &source {
            Source::App(bundle) => processes()
                .into_iter()
                .filter(|p| p.bundle_id == *bundle || p.bundle_id.starts_with(&format!("{bundle}.")))
                .map(|p| p.object)
                .collect(),
            Source::AllSystemAudio => Vec::new(),
        };
        if matches!(source, Source::App(_)) && ids.is_empty() {
            return Err("The app is not playing audio yet, so there is nothing to record. Start the call first.".into());
        }
        // SAFETY: Objective-C calls on objects made here. `CATapDescription` is in CoreAudio, linked above.
        unsafe {
            let array: Retained<AnyObject> = msg_send![class!(NSMutableArray), array];
            for id in &ids {
                let number: Retained<AnyObject> = msg_send![class!(NSNumber), numberWithUnsignedInt: *id];
                let _: () = msg_send![&*array, addObject: &*number];
            }
            let allocated: *mut AnyObject = msg_send![class!(CATapDescription), alloc];
            if allocated.is_null() {
                return Err("This version of macOS cannot record one app's audio. It needs macOS 14.2 or later.".into());
            }
            let description: *mut AnyObject = match source {
                Source::App(_) => msg_send![allocated, initStereoMixdownOfProcesses: &*array],
                Source::AllSystemAudio => msg_send![allocated, initStereoGlobalTapButExcludeProcesses: &*array],
            };
            let description: Retained<AnyObject> = Retained::from_raw(description).ok_or("The tap could not be described.")?;
            let _: () = msg_send![&*description, setPrivate: true];
            // 0 is `CATapUnmuted`: the person still hears the app.
            let _: () = msg_send![&*description, setMuteBehavior: 0isize];
            let uuid: Retained<AnyObject> = msg_send![&*description, UUID];
            let uuid_text: Retained<NSString> = msg_send![&*uuid, UUIDString];
            let uuid_text = uuid_text.to_string();

            let mut tap: ObjectId = 0;
            let status = AudioHardwareCreateProcessTap(Retained::as_ptr(&description) as *mut AnyObject, &mut tap);
            if status != 0 {
                return Err(format!("{denied} (Core Audio status {status})"));
            }
            let format: StreamFormat = read(tap, b"tfmt").unwrap_or(StreamFormat { rate: 48_000.0, channels: 2, ..Default::default() });
            let rate = if format.rate > 0.0 { format.rate as u32 } else { 48_000 };
            let channels = format.channels.max(1) as usize;

            let output_uid = default_output_uid();
            let uid = CFString::new(&format!("ai.ironpet.meeting-tap.{uuid_text}"));
            let mut pairs: Vec<(CFString, CFType)> = vec![
                (CFString::new("name"), CFString::new("ironpet meeting tap").as_CFType()),
                (CFString::new("uid"), uid.as_CFType()),
                (CFString::new("private"), CFBoolean::true_value().as_CFType()),
                (CFString::new("stacked"), CFBoolean::false_value().as_CFType()),
                (CFString::new("tapautostart"), CFBoolean::true_value().as_CFType()),
            ];
            if let Some(output) = &output_uid {
                pairs.push((CFString::new("master"), CFString::new(output).as_CFType()));
                let sub = CFDictionary::from_CFType_pairs(&[(CFString::new("uid").as_CFType(), CFString::new(output).as_CFType())]);
                pairs.push((CFString::new("subdevices"), CFArray::from_CFTypes(&[sub]).as_CFType()));
            }
            let tap_entry = CFDictionary::from_CFType_pairs(&[
                (CFString::new("uid").as_CFType(), CFString::new(&uuid_text).as_CFType()),
                (CFString::new("drift").as_CFType(), CFBoolean::true_value().as_CFType()),
            ]);
            pairs.push((CFString::new("taps"), CFArray::from_CFTypes(&[tap_entry]).as_CFType()));
            let dictionary = CFDictionary::from_CFType_pairs(&pairs.iter().map(|(k, v)| (k.as_CFType(), v.clone())).collect::<Vec<_>>());

            let mut device: ObjectId = 0;
            let status = AudioHardwareCreateAggregateDevice(dictionary.as_concrete_TypeRef().cast(), &mut device);
            if status != 0 {
                AudioHardwareDestroyProcessTap(tap);
                return Err(format!("The tap could not be attached to a device (Core Audio status {status})."));
            }
            let (tx, rx) = channel();
            let sink = Box::into_raw(Box::new(Sink { tx, resampler: Resampler::new(rate, SAMPLE_RATE, channels as u16), channels }));
            let mut proc_id: *mut c_void = std::ptr::null_mut();
            let mut status = AudioDeviceCreateIOProcID(device, callback, sink.cast(), &mut proc_id);
            if status == 0 {
                status = AudioDeviceStart(device, proc_id);
            }
            if status != 0 {
                if !proc_id.is_null() {
                    AudioDeviceDestroyIOProcID(device, proc_id);
                }
                AudioHardwareDestroyAggregateDevice(device);
                AudioHardwareDestroyProcessTap(tap);
                drop(Box::from_raw(sink));
                return Err(format!("{denied} (Core Audio status {status})"));
            }
            Ok((Self { tap, device, proc_id, sink }, rx))
        }
    }
}

fn default_output_uid() -> Option<String> {
    let device: ObjectId = read(SYSTEM, b"dOut")?;
    read_string(device, b"uid ")
}

impl Drop for Tap {
    fn drop(&mut self) {
        // SAFETY: the ids and the proc were made by `start`, and the sink is freed after the proc is destroyed, so no callback runs.
        unsafe {
            AudioDeviceStop(self.device, self.proc_id);
            AudioDeviceDestroyIOProcID(self.device, self.proc_id);
            AudioHardwareDestroyAggregateDevice(self.device);
            AudioHardwareDestroyProcessTap(self.tap);
            drop(Box::from_raw(self.sink));
        }
    }
}

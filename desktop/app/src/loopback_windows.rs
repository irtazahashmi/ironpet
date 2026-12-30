//! Records one app's audio, or everything the default output plays, through WASAPI loopback. One app uses process loopback
//! (`AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK`, Windows 10 build 20348 and Windows 11): it takes the audio of a process and the
//! processes it started, so Teams' and Chrome's helper processes are included. Everything else uses the loopback of the default render
//! device, which every Windows version since Vista has.
//!
//! The client is asked for 48 kHz stereo 16-bit with automatic conversion, and `Feeder` brings that to 16 kHz mono. The thread polls
//! every 10 ms. Loopback delivers nothing while the app is silent, so `Feeder::keep_pace` fills the gap with silence.

use std::mem::{size_of, ManuallyDrop};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use ironpet_shell_core::call_apps::{program_name, CallApp};
use ironpet_shell_core::capture_audio::{TrackKind, TrackSink};
use ironpet_shell_core::meeting_capture::{Feeder, Source};
use windows::core::{implement, Interface, Ref};
use windows::Win32::Foundation::RPC_E_CHANGED_MODE;
use windows::Win32::Media::Audio::{
    eConsole, eRender, ActivateAudioInterfaceAsync, IActivateAudioInterfaceAsyncOperation, IActivateAudioInterfaceCompletionHandler,
    IActivateAudioInterfaceCompletionHandler_Impl, IAudioCaptureClient, IAudioClient, IMMDeviceEnumerator, MMDeviceEnumerator,
    AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
    AUDIOCLIENT_ACTIVATION_PARAMS, AUDIOCLIENT_ACTIVATION_PARAMS_0, AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK, AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS,
    PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE, VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, WAVEFORMATEX, WAVE_FORMAT_PCM,
};
use windows::Win32::System::Com::StructuredStorage::{PROPVARIANT, PROPVARIANT_0, PROPVARIANT_0_0, PROPVARIANT_0_0_0};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, BLOB, CLSCTX_ALL, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::VT_BLOB;
use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS};

use crate::meeting_devices::Them;

const RATE: u32 = 48_000;
const CHANNELS: u16 = 2;

pub struct Loopback {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl Loopback {
    pub fn start(them: Them, sink: Arc<Mutex<dyn TrackSink>>) -> Result<Loopback, String> {
        let target = match them {
            Them::App(app) => Some((app.name, root_process(app).ok_or_else(|| format!("{} is not running.", app.name))?)),
            Them::AllSystemAudio => None,
        };
        let stop = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready) = channel::<Result<(), String>>();
        let flag = stop.clone();
        let thread = std::thread::spawn(move || run(target, sink, flag, ready_tx));
        match ready.recv() {
            Ok(Ok(())) => Ok(Loopback { stop, thread: Some(thread) }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => Err("The recording of the app's audio did not start.".into()),
        }
    }
}

impl Source for Loopback {
    fn stop(mut self: Box<Self>) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// The process of an app that no other process of the same app started: the root of its tree, which process loopback takes whole.
fn root_process(app: &CallApp) -> Option<u32> {
    let mut all: Vec<(u32, u32, String)> = Vec::new();
    // SAFETY: a snapshot handle that is closed below, and a PROCESSENTRY32W whose size is set before the first call.
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return None;
        }
        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = size_of::<PROCESSENTRY32W>() as u32;
        let mut more = Process32FirstW(snapshot, &mut entry) != 0;
        while more {
            let len = entry.szExeFile.iter().position(|c| *c == 0).unwrap_or(entry.szExeFile.len());
            all.push((entry.th32ProcessID, entry.th32ParentProcessID, program_name(&String::from_utf16_lossy(&entry.szExeFile[..len]))));
            more = Process32NextW(snapshot, &mut entry) != 0;
        }
        CloseHandle(snapshot);
    }
    let ours = |name: &str| app.programs.contains(&name);
    let members: Vec<&(u32, u32, String)> = all.iter().filter(|(_, _, n)| ours(n)).collect();
    members.iter().filter(|(_, parent, _)| !members.iter().any(|(pid, _, _)| pid == parent)).map(|(pid, _, _)| *pid).min()
}

#[implement(IActivateAudioInterfaceCompletionHandler)]
struct Handler {
    done: Sender<()>,
}

impl IActivateAudioInterfaceCompletionHandler_Impl for Handler_Impl {
    fn ActivateCompleted(&self, _operation: Ref<'_, IActivateAudioInterfaceAsyncOperation>) -> windows::core::Result<()> {
        let _ = self.done.send(());
        Ok(())
    }
}

fn format() -> WAVEFORMATEX {
    let block = CHANNELS * 2;
    WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: CHANNELS,
        nSamplesPerSec: RATE,
        nAvgBytesPerSec: RATE * block as u32,
        nBlockAlign: block,
        wBitsPerSample: 16,
        cbSize: 0,
    }
}

/// The audio client of one process tree. The activation completes on another thread, so the handler signals a channel.
fn process_client(pid: u32) -> Result<IAudioClient, String> {
    let mut params = AUDIOCLIENT_ACTIVATION_PARAMS {
        ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
        Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
            ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS { TargetProcessId: pid, ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE },
        },
    };
    let blob = PROPVARIANT_0_0_0 { blob: BLOB { cbSize: size_of::<AUDIOCLIENT_ACTIVATION_PARAMS>() as u32, pBlobData: &mut params as *mut _ as *mut u8 } };
    // Not dropped: the blob points at `params` on this stack, and a PROPVARIANT clear would free it as COM memory.
    let property = ManuallyDrop::new(PROPVARIANT {
        Anonymous: PROPVARIANT_0 { Anonymous: ManuallyDrop::new(PROPVARIANT_0_0 { vt: VT_BLOB, wReserved1: 0, wReserved2: 0, wReserved3: 0, Anonymous: blob }) },
    });
    let (done, completed) = channel();
    let handler: IActivateAudioInterfaceCompletionHandler = Handler { done }.into();
    // SAFETY: `property` and `params` outlive the call, and the operation is read after the handler says it completed.
    let operation = unsafe {
        ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, &IAudioClient::IID, Some(&*property as *const PROPVARIANT), &handler)
    }
    .map_err(|e| format!("This version of Windows cannot record one app's audio: {e}"))?;
    completed.recv_timeout(Duration::from_secs(5)).map_err(|_| "Windows did not answer the request to record the app's audio.".to_string())?;
    let mut result = windows::core::HRESULT(0);
    let mut client: Option<windows::core::IUnknown> = None;
    // SAFETY: both out parameters are locals that live through the call.
    unsafe { operation.GetActivateResult(&mut result, &mut client) }.map_err(|e| format!("The app's audio cannot be recorded: {e}"))?;
    result.ok().map_err(|e| format!("The app's audio cannot be recorded: {e}"))?;
    client.ok_or("Windows gave no audio client.")?.cast::<IAudioClient>().map_err(|e| e.to_string())
}

/// The audio client that records what the default output plays.
fn system_client() -> Result<IAudioClient, String> {
    // SAFETY: COM is started on this thread, and the interfaces are used on it only.
    unsafe {
        let enumerator: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| e.to_string())?;
        let device = enumerator.GetDefaultAudioEndpoint(eRender, eConsole).map_err(|e| format!("No speaker was found: {e}"))?;
        device.Activate::<IAudioClient>(CLSCTX_ALL, None).map_err(|e| e.to_string())
    }
}

fn run(target: Option<(&'static str, u32)>, sink: Arc<Mutex<dyn TrackSink>>, stop: Arc<AtomicBool>, ready: Sender<Result<(), String>>) {
    // SAFETY: balanced with `CoUninitialize` below, unless another part of the app already set the apartment model on this thread.
    let com = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let owns_com = com.is_ok() && com != RPC_E_CHANGED_MODE;
    let opened = open(target).and_then(|(client, capture)| {
        // SAFETY: the client was initialised with `format()` and is started once.
        unsafe { client.Start() }.map_err(|e| format!("The recording of the app's audio did not start: {e}"))?;
        Ok((client, capture))
    });
    match opened {
        Ok((client, capture)) => {
            let _ = ready.send(Ok(()));
            capture_loop(&capture, &sink, &stop);
            // SAFETY: the client is started and stopped on this thread.
            let _ = unsafe { client.Stop() };
        }
        Err(e) => {
            let _ = ready.send(Err(e));
        }
    }
    if owns_com {
        // SAFETY: pairs with the successful `CoInitializeEx` above.
        unsafe { CoUninitialize() };
    }
}

fn open(target: Option<(&'static str, u32)>) -> Result<(IAudioClient, IAudioCaptureClient), String> {
    let client = match target {
        Some((_, pid)) => process_client(pid)?,
        None => system_client()?,
    };
    let wfx = format();
    let flags = AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    // SAFETY: `wfx` lives through the call and is a plain PCM format.
    unsafe { client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 2_000_000, 0, &wfx, None) }.map_err(|e| format!("The audio cannot be recorded: {e}"))?;
    // SAFETY: the client is initialised.
    let capture = unsafe { client.GetService::<IAudioCaptureClient>() }.map_err(|e| e.to_string())?;
    Ok((client, capture))
}

fn capture_loop(capture: &IAudioCaptureClient, sink: &Arc<Mutex<dyn TrackSink>>, stop: &AtomicBool) {
    let mut feeder = Feeder::new(TrackKind::Them, RATE, CHANNELS, sink.clone(), Arc::new(Mutex::new(0.0)));
    let started = Instant::now();
    while !stop.load(Ordering::SeqCst) {
        // SAFETY: the capture client belongs to this thread; the buffer is read before `ReleaseBuffer`.
        unsafe {
            while let Ok(frames) = capture.GetNextPacketSize() {
                if frames == 0 {
                    break;
                }
                let (mut data, mut got, mut flags) = (std::ptr::null_mut(), 0u32, 0u32);
                if capture.GetBuffer(&mut data, &mut got, &mut flags, None, None).is_err() {
                    break;
                }
                // AUDCLNT_BUFFERFLAGS_SILENT (2): the buffer holds no valid data. The track gets silence from `keep_pace`.
                if flags & 2 == 0 && !data.is_null() {
                    let samples = std::slice::from_raw_parts(data as *const i16, got as usize * CHANNELS as usize);
                    feeder.feed_i16(samples);
                }
                let _ = capture.ReleaseBuffer(got);
            }
        }
        feeder.keep_pace(started.elapsed().as_secs_f64());
        std::thread::sleep(Duration::from_millis(10));
    }
}

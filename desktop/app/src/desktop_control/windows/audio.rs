//! The output volume, which the agent reads after a volume key to say where it is.

use windows::Win32::Media::Audio::Endpoints::IAudioEndpointVolume;
use windows::Win32::Media::Audio::{eConsole, eRender, IMMDeviceEnumerator, MMDeviceEnumerator};
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_ALL};

/// The volume of the default output, 0 to 1, and whether it is muted. None when Windows says nothing. Runs on a thread that started COM.
pub(super) fn output_volume() -> Option<(f64, bool)> {
    // SAFETY: COM is started on the calling thread, which uses the interfaces and drops them here.
    unsafe {
        let enumerator: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).ok()?;
        let device = enumerator.GetDefaultAudioEndpoint(eRender, eConsole).ok()?;
        let volume = device.Activate::<IAudioEndpointVolume>(CLSCTX_ALL, None).ok()?;
        let level = volume.GetMasterVolumeLevelScalar().ok()?;
        let muted = volume.GetMute().ok()?.as_bool();
        Some((f64::from(level), muted))
    }
}

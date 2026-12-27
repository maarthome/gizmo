//! Gizmo as an LV2 instrument.
//!
//! nih-plug exports VST3 and CLAP only, so this is a second, small shell
//! around the same engine for the LV2 hosts: MOD-UI on a pi-Stomp, PiPedal
//! and zynthian. It has no interface of its own; those hosts build their
//! controls from the port descriptions in `gizmo.ttl`.
//!
//! The engine itself is shared with `gizmo-plugin`, file for file, through
//! the `#[path]` modules below. None of them mentions nih-plug, so nothing of
//! the VST3/CLAP build is compiled into this one. Keeping them shared rather
//! than copied means a fix to the engine reaches both plugins at once.
//!
//! Ports, in order:
//!   0        MIDI in (atom sequence)
//!   1, 2     audio out, left and right
//!   3 .. 10  the five FIZMO dials, the mod wheel, pressure, MIDI volume
//!   11       output gain

#![allow(clippy::missing_safety_doc)] // The LV2 entry points are all unsafe by nature.

#[path = "../../gizmo-plugin/src/banks.rs"]
pub mod banks;
#[path = "../../gizmo-plugin/src/engine.rs"]
pub mod engine;
#[path = "../../gizmo-plugin/src/files.rs"]
pub mod files;
#[path = "../../gizmo-plugin/src/output.rs"]
pub mod output;
#[path = "../../gizmo-plugin/src/patch.rs"]
pub mod patch;
#[path = "../../gizmo-plugin/src/priority.rs"]
mod priority;
#[path = "../../gizmo-plugin/src/resampler.rs"]
pub mod resampler;

mod lv2sys;

use std::ffi::{CStr, c_char, c_void};
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::time::Duration;

use engine::{AUDIO_RING, DIALS, Engine, LEAD, MidiEvent, Shared};
use files::Store;
use lv2sys::{AtomSequence, Descriptor, Feature, Handle, UridMap};
use output::Output;
use resampler::NATIVE_RATE;

/// The URI the host knows this plugin by. It must match `gizmo.ttl`.
const PLUGIN_URI: &[u8] = b"https://github.com/maarthome/gizmo/lv2\0";

/// Where each dial sits when nothing has touched it, as in the VST3 and CLAP.
const REST: [u8; DIALS] = [64, 64, 64, 64, 64, 0, 0, 127];

const PORT_MIDI_IN: u32 = 0;
const PORT_OUT_L: u32 = 1;
const PORT_OUT_R: u32 = 2;
const PORT_DIAL_0: u32 = 3;
const PORT_GAIN: u32 = 3 + DIALS as u32;

struct Gizmo {
    shared: Arc<Shared>,
    engine: Option<Engine>,
    out: Output,
    /// Host sample rate.
    rate: f64,
    /// Native samples per host sample.
    ratio: f64,
    /// Samples kept ready ahead of the host.
    lead: usize,
    /// The largest block the host has asked for so far.
    block: u32,
    /// What each dial was last set to, so only changes are passed on.
    dials: [u8; DIALS],
    /// The host's number for `midi:MidiEvent`.
    midi_urid: u32,

    // The ports, as the host connected them.
    midi_in: *const AtomSequence,
    out_l: *mut f32,
    out_r: *mut f32,
    dial_ports: [*const f32; DIALS],
    gain_port: *const f32,
}

impl Gizmo {
    fn new(rate: f64, features: *const *const Feature) -> Self {
        let mut midi_urid = 0;

        // Find the host's URID map and ask it for the MIDI event type.
        if !features.is_null() {
            let mut at = features;
            // SAFETY: LV2 ends the feature array with a null pointer, and
            // every entry before it points at a feature.
            while let Some(feature) = unsafe { (*at).as_ref() } {
                // SAFETY: a feature's URI is a null-terminated string.
                let uri = unsafe { CStr::from_ptr(feature.uri) };
                if uri.to_bytes_with_nul() == lv2sys::URID_MAP_URI {
                    let map = feature.data.cast::<UridMap>();
                    // SAFETY: the host promises a URID_Map behind this URI.
                    if let Some(map) = unsafe { map.as_ref() }
                        && let Some(f) = map.map
                    {
                        // SAFETY: calling the host's own mapping function.
                        midi_urid = unsafe {
                            f(map.handle, lv2sys::MIDI_EVENT_URI.as_ptr().cast::<c_char>())
                        };
                    }
                }
                // SAFETY: still inside the array, which the null entry ends.
                at = unsafe { at.add(1) };
            }
        }

        let shared = Shared::new(Store::default());
        shared.analyzer.set_rate(rate as f32);

        Self {
            shared,
            engine: None,
            out: Output::new(rate),
            rate,
            ratio: NATIVE_RATE / rate,
            lead: LEAD,
            block: 0,
            dials: REST,
            midi_urid,
            midi_in: std::ptr::null(),
            out_l: std::ptr::null_mut(),
            out_r: std::ptr::null_mut(),
            dial_ports: [std::ptr::null(); DIALS],
            gain_port: std::ptr::null(),
        }
    }

    /// Starts the worker, which boots the instrument. Safe to call again.
    fn start(&mut self) {
        if self.engine.is_none() {
            let settings = self.shared.store.settings();
            self.engine = Some(Engine::start(&self.shared, settings));
        }
        self.out.reset(self.shared.dac.load(Relaxed));
    }

    /// Keeps enough sound ready for the largest block the host has asked for.
    fn fit_block(&mut self, samples: u32) {
        if samples <= self.block {
            return;
        }
        self.block = samples;
        let block = (f64::from(samples) * self.ratio).ceil() as usize;
        self.lead = (block + 128).clamp(LEAD, AUDIO_RING / 2);
        self.shared.lead.store(self.lead as u32, Relaxed);
    }

    /// Passes on whatever the host has moved since the last block.
    fn pass_on_dials(&mut self) {
        for n in 0..DIALS {
            // SAFETY: a connected control port holds one float for the block.
            let Some(value) = (unsafe { self.dial_ports[n].as_ref() }) else {
                continue;
            };
            let v = value.round().clamp(0.0, 127.0) as u8;
            if self.dials[n] != v {
                self.dials[n] = v;
                self.shared.dial(n, v, REST[n]);
            }
        }
    }

    fn silence(&self, samples: u32) {
        for ch in [self.out_l, self.out_r] {
            if !ch.is_null() {
                // SAFETY: the host connected a buffer of `samples` floats.
                unsafe { std::ptr::write_bytes(ch, 0, samples as usize) };
            }
        }
    }

    fn run(&mut self, samples: u32) {
        self.fit_block(samples);
        self.pass_on_dials();

        if self.out_l.is_null() || self.out_r.is_null() {
            return;
        }
        if self.engine.is_none() {
            self.silence(samples);
            return;
        }

        // SAFETY: a connected control port holds one float for the block.
        let db = unsafe { self.gain_port.as_ref() }.copied().unwrap_or(0.0);
        let gain = 10f32.powf(db.clamp(-36.0, 24.0) / 20.0);
        let dac = self.shared.dac.load(Relaxed);
        let base = self.shared.base_channel.load(Relaxed);

        // An event is due when the sound made now will be heard: the converter
        // holds some samples back, so the worker stays that much less ahead.
        let now = self.shared.consumed.load(Relaxed) + (self.lead - self.out.held()) as u64;

        let engine = self.engine.as_mut().expect("checked just above");

        // SAFETY: the host connected an atom sequence to the MIDI port.
        for (frames, type_, data, len) in unsafe { lv2sys::events(self.midi_in) } {
            if type_ != self.midi_urid || len == 0 || len > 3 {
                continue; // Not MIDI, or a long message the engine has no room for.
            }
            let mut bytes = [0u8; 3];
            // SAFETY: the event body holds `len` bytes, and `len` is at most 3.
            unsafe { std::ptr::copy_nonoverlapping(data, bytes.as_mut_ptr(), len) };
            // Presets play on the channel the instrument is set to.
            bytes[0] = bytes[0] & 0xF0 | (bytes[0] + base) & 15;
            let at = now + (f64::from(frames.max(0) as u32) * self.ratio) as u64;
            let _ = engine.midi.push(MidiEvent {
                at,
                data: bytes,
                len: len as u8,
            });
        }

        engine.begin(Duration::from_secs_f64(f64::from(samples) / self.rate));
        for i in 0..samples as usize {
            let x = self.out.pull(dac, || engine.pull()).map(|x| x * gain);
            self.shared.analyzer.push(x);
            // SAFETY: the host connected buffers of `samples` floats.
            unsafe {
                *self.out_l.add(i) = x[0];
                *self.out_r.add(i) = x[1];
            }
        }

        let lead = self.lead - self.out.held();
        self.shared.lead.store(lead as u32, Relaxed);
        self.shared.wake();
    }
}

// ----------------------------------------------------------- the LV2 shell --

unsafe extern "C" fn instantiate(
    _descriptor: *const Descriptor,
    rate: f64,
    _bundle: *const c_char,
    features: *const *const Feature,
) -> Handle {
    // A rate the host did not fill in would divide by zero further down.
    let rate = if rate.is_finite() && rate > 0.0 {
        rate
    } else {
        NATIVE_RATE
    };
    let mut plugin = Box::new(Gizmo::new(rate, features));
    // Boot now, so the operating system is up by the time the host plays.
    plugin.start();
    Box::into_raw(plugin).cast::<c_void>()
}

unsafe extern "C" fn connect_port(handle: Handle, port: u32, data: *mut c_void) {
    // SAFETY: the host passes back the handle instantiate returned.
    let Some(plugin) = (unsafe { handle.cast::<Gizmo>().as_mut() }) else {
        return;
    };
    match port {
        PORT_MIDI_IN => plugin.midi_in = data.cast::<AtomSequence>(),
        PORT_OUT_L => plugin.out_l = data.cast::<f32>(),
        PORT_OUT_R => plugin.out_r = data.cast::<f32>(),
        PORT_GAIN => plugin.gain_port = data.cast::<f32>(),
        n if (PORT_DIAL_0..PORT_GAIN).contains(&n) => {
            plugin.dial_ports[(n - PORT_DIAL_0) as usize] = data.cast::<f32>();
        }
        _ => {}
    }
}

unsafe extern "C" fn activate(handle: Handle) {
    // SAFETY: the host passes back the handle instantiate returned.
    if let Some(plugin) = unsafe { handle.cast::<Gizmo>().as_mut() } {
        plugin.start();
        if let Some(engine) = &mut plugin.engine {
            engine.flush();
        }
    }
}

unsafe extern "C" fn run(handle: Handle, samples: u32) {
    // SAFETY: the host passes back the handle instantiate returned.
    if let Some(plugin) = unsafe { handle.cast::<Gizmo>().as_mut() } {
        plugin.run(samples);
    }
}

unsafe extern "C" fn deactivate(handle: Handle) {
    // SAFETY: the host passes back the handle instantiate returned.
    if let Some(plugin) = (unsafe { handle.cast::<Gizmo>().as_mut() })
        && let Some(engine) = &mut plugin.engine
    {
        engine.flush();
    }
}

unsafe extern "C" fn cleanup(handle: Handle) {
    if handle.is_null() {
        return;
    }
    // SAFETY: the host hands back the pointer from instantiate, once.
    // Dropping the Engine stops the worker thread.
    drop(unsafe { Box::from_raw(handle.cast::<Gizmo>()) });
}

unsafe extern "C" fn extension_data(_uri: *const c_char) -> *const c_void {
    std::ptr::null()
}

static DESCRIPTOR: Descriptor = Descriptor {
    uri: PLUGIN_URI.as_ptr().cast::<c_char>(),
    instantiate: Some(instantiate),
    connect_port: Some(connect_port),
    activate: Some(activate),
    run: Some(run),
    deactivate: Some(deactivate),
    cleanup: Some(cleanup),
    extension_data: Some(extension_data),
};

/// The entry point every LV2 host looks for.
#[unsafe(no_mangle)]
pub extern "C" fn lv2_descriptor(index: u32) -> *const Descriptor {
    if index == 0 {
        &raw const DESCRIPTOR
    } else {
        std::ptr::null()
    }
}

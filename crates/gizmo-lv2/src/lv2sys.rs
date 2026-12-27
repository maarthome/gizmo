//! The parts of the LV2 C ABI this plugin needs.
//!
//! LV2's core ABI is small and has not changed, so these are hand written
//! rather than pulled in as bindings from another crate.

use std::ffi::{c_char, c_void};

pub type Handle = *mut c_void;
pub type Urid = u32;

/// `LV2_Feature`: a host service, named by URI.
#[repr(C)]
pub struct Feature {
    pub uri: *const c_char,
    pub data: *mut c_void,
}

/// `LV2_Descriptor`: what `lv2_descriptor()` hands back to the host.
#[repr(C)]
pub struct Descriptor {
    pub uri: *const c_char,
    pub instantiate: Option<
        unsafe extern "C" fn(*const Descriptor, f64, *const c_char, *const *const Feature) -> Handle,
    >,
    pub connect_port: Option<unsafe extern "C" fn(Handle, u32, *mut c_void)>,
    pub activate: Option<unsafe extern "C" fn(Handle)>,
    pub run: Option<unsafe extern "C" fn(Handle, u32)>,
    pub deactivate: Option<unsafe extern "C" fn(Handle)>,
    pub cleanup: Option<unsafe extern "C" fn(Handle)>,
    pub extension_data: Option<unsafe extern "C" fn(*const c_char) -> *const c_void>,
}

// SAFETY: the descriptor is a table of plain pointers to static data and
// `extern "C"` functions, written once and then only read by the host.
unsafe impl Sync for Descriptor {}

/// `LV2_URID_Map`: turns a URI into the number the host uses for it.
#[repr(C)]
pub struct UridMap {
    pub handle: *mut c_void,
    pub map: Option<unsafe extern "C" fn(*mut c_void, *const c_char) -> Urid>,
}

pub const URID_MAP_URI: &[u8] = b"http://lv2plug.in/ns/ext/urid#map\0";
pub const MIDI_EVENT_URI: &[u8] = b"http://lv2plug.in/ns/ext/midi#MidiEvent\0";

/// `LV2_Atom`: the header every atom starts with.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Atom {
    pub size: u32,
    pub type_: u32,
}

/// `LV2_Atom_Event`: one event in a sequence, its body following the header.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AtomEvent {
    /// A union in C, of frames (i64) or beats (f64). Audio ports use frames.
    pub time_frames: i64,
    pub body: Atom,
}

/// `LV2_Atom_Sequence_Body`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AtomSequenceBody {
    pub unit: u32,
    pub pad: u32,
}

/// `LV2_Atom_Sequence`: the whole of what an atom input port points at.
#[repr(C)]
pub struct AtomSequence {
    pub atom: Atom,
    pub body: AtomSequenceBody,
}

/// The events of a sequence, in order.
///
/// # Safety
///
/// `seq` must be a sequence the host connected to an atom input port, valid
/// for the length of the call.
pub unsafe fn events(seq: *const AtomSequence) -> impl Iterator<Item = (i64, u32, *const u8, usize)> {
    let mut at: *const u8 = std::ptr::null();
    let mut end: *const u8 = std::ptr::null();
    if !seq.is_null() {
        // SAFETY: the caller guarantees a valid sequence.
        let size = unsafe { (*seq).atom.size } as usize;
        // SAFETY: the body follows the atom header; the events follow the body.
        let body = unsafe { std::ptr::addr_of!((*seq).body) }.cast::<u8>();
        // SAFETY: `size` counts the bytes from the body onwards, as LV2 defines it.
        end = unsafe { body.add(size) };
        // SAFETY: still inside the same allocation while size >= the body.
        at = unsafe { body.add(size_of::<AtomSequenceBody>()) };
    }

    std::iter::from_fn(move || {
        if at.is_null() || at >= end {
            return None;
        }
        let ev = at.cast::<AtomEvent>();
        // SAFETY: `at` is inside the sequence, and an event header fits.
        let (frames, type_, size) = unsafe {
            (
                (*ev).time_frames,
                (*ev).body.type_,
                (*ev).body.size as usize,
            )
        };
        // SAFETY: the body follows its header, and the host sized the port.
        let data = unsafe { at.add(size_of::<AtomEvent>()) };
        // Each event is padded to a multiple of eight bytes.
        let step = size_of::<AtomEvent>() + ((size + 7) & !7);
        // SAFETY: stepping stays inside the sequence, and the loop stops at `end`.
        at = unsafe { at.add(step) };
        Some((frames, type_, data, size))
    })
}

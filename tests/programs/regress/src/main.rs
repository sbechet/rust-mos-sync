//! Bugs the MOS toolchain once had; each check prints a line.
//!
//! - fmt: `fmt::Arguments` told a static `str` from an argument array by the lowest bit
//!   of a pointer. The MOS soft stack is not aligned, so an argument array at an odd
//!   address printed the template and the memory after it (patch 0013).
//! - float: compiler_builtins returned 16-bit results for `__eqsf2` and its kin; LLVM-MOS
//!   reads 32 bits, so float comparisons were random (patch 0011).
#![no_std]
#![no_main]

use core::ffi::c_int;
use core::fmt::Write;
use core::hint::black_box;
use core::panic::PanicInfo;

unsafe extern "C" {
    // llvm-mos SDK libc; on mos-sim it writes to the simulator's stdout.
    fn putchar(c: c_int) -> c_int;
    fn abort() -> !;
}

fn puts(s: &str) {
    for b in s.bytes() {
        unsafe { putchar(b as c_int) };
    }
}

/// Formats into a fixed buffer.
struct Buf {
    bytes: [u8; 32],
    len: usize,
}

impl Write for Buf {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let end = self.len + s.len();
        if end > self.bytes.len() {
            return Err(core::fmt::Error);
        }
        self.bytes[self.len..end].copy_from_slice(s.as_bytes());
        self.len = end;
        Ok(())
    }
}

/// Formats in a frame of its own on the soft stack (it is recursive). LLVM-MOS aligns that
/// frame's objects to 2 against the stack pointer, so the argument array is odd if the
/// stack pointer is.
#[inline(never)]
fn formats(depth: u8) -> bool {
    let inner = depth == 0 || formats(depth - 1);
    let mut buf = Buf { bytes: [0; 32], len: 0 };
    let ok = write!(buf, "{}={}", black_box(depth), black_box(300u16)).is_ok()
        && buf.len == 5
        && buf.bytes[0] == b'0' + depth
        && &buf.bytes[1..5] == b"=300";
    inner && ok
}

/// Calls `formats` from a soft-stack frame (it is recursive) that holds N bytes: the frames
/// of `shifted::<1>` and `shifted::<2>` differ by one byte, so one of them makes the stack
/// pointer odd.
#[inline(never)]
fn shifted<const N: usize>(depth: u8) -> bool {
    let mut pad = [0u8; N];
    black_box(&mut pad);
    let ok = if depth == 0 { formats(1) } else { shifted::<N>(depth - 1) };
    black_box(&mut pad);
    ok
}

fn fmt_ok() -> bool {
    shifted::<1>(0) && shifted::<2>(0) && format_args!("plain").as_str() == Some("plain")
}

fn float_ok() -> bool {
    let (one, two, nan) = (black_box(1.5f32), black_box(2.5f32), black_box(f32::NAN));
    let (one_d, two_d) = (black_box(1.5f64), black_box(2.5f64));
    one == one && one < two && two > one && one <= one && !(one > two) && one != two
        && nan != nan && !(nan < one) && !(nan >= one)
        && black_box(0.0f32) == black_box(-0.0f32)
        && one_d < two_d && one_d == one_d && !(two_d <= one_d)
}

#[unsafe(no_mangle)]
pub extern "C" fn main() -> c_int {
    let fmt = fmt_ok();
    puts(if fmt { "fmt ok\n" } else { "fmt WRONG\n" });
    let float = float_ok();
    puts(if float { "float ok\n" } else { "float WRONG\n" });
    if fmt && float { 0 } else { 1 }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    unsafe { abort() }
}

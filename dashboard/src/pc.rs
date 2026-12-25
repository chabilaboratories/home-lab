//! Memory available now and processor use since the previous sample.

use serde_json::{Value, json};

#[repr(C)]
#[derive(Default)]
struct Memory {
    length: u32,
    load: u32,
    total: u64,
    free: u64,
    // Page file, virtual memory and extended virtual memory fields.
    unused: [u64; 5],
}

#[repr(C)]
#[derive(Default)]
struct FileTime {
    low: u32,
    high: u32,
}

impl FileTime {
    fn ticks(&self) -> u64 {
        (u64::from(self.high) << 32) | u64::from(self.low)
    }
}

#[link(name = "kernel32")]
unsafe extern "system" {
    // Both calls fill caller-owned Windows structures and return zero on failure.
    fn GlobalMemoryStatusEx(memory: *mut Memory) -> i32;
    fn GetSystemTimes(idle: *mut FileTime, kernel: *mut FileTime, user: *mut FileTime) -> i32;
}

#[derive(Default)]
pub struct Cpu {
    previous: Option<(u64, u64)>,
}

impl Cpu {
    fn percent(&mut self) -> Option<u64> {
        let mut idle = FileTime::default();
        let mut kernel = FileTime::default();
        let mut user = FileTime::default();
        // SAFETY: three distinct, writable FILETIMEs live through this call.
        if unsafe { GetSystemTimes(&mut idle, &mut kernel, &mut user) } == 0 {
            return None;
        }
        // Windows includes idle time in kernel time.
        let total = kernel.ticks() + user.ticks();
        let idle = idle.ticks();
        let (last, last_idle) = self.previous.replace((total, idle))?;
        let elapsed = total.checked_sub(last)?;
        let busy = elapsed.saturating_sub(idle.checked_sub(last_idle)?);
        (busy * 100 + elapsed / 2).checked_div(elapsed)
    }

    pub fn sample(&mut self) -> Value {
        let mut memory = Memory { length: size_of::<Memory>() as u32, ..Memory::default() };
        // SAFETY: memory has the C layout and size of MEMORYSTATUSEX.
        let ok = unsafe { GlobalMemoryStatusEx(&mut memory) } != 0;
        let gb = |bytes| ok.then(|| (bytes as f64 * 10.0 / 1_073_741_824.0).round() / 10.0);
        json!({
            "memory_total_gb": gb(memory.total),
            "memory_free_gb": gb(memory.free),
            "cpu_percent": self.percent(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_reports_memory_and_cpu_between_samples() {
        let mut cpu = Cpu::default();
        assert!(cpu.sample()["cpu_percent"].is_null());
        std::thread::sleep(std::time::Duration::from_millis(100));
        let pc = cpu.sample();
        let total = pc["memory_total_gb"].as_f64().unwrap();
        let free = pc["memory_free_gb"].as_f64().unwrap();
        assert!(total > 0.5 && free > 0.0 && free <= total);
        assert!(pc["cpu_percent"].as_u64().unwrap() <= 100);
    }
}

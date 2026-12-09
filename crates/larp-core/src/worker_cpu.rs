//! Optional Windows CPU-set selection for background workers.

#[cfg(any(windows, test))]
fn prefers_efficient(value: Option<&str>) -> bool {
    value.is_some_and(|value| value.trim().eq_ignore_ascii_case("efficient"))
}

#[cfg(any(windows, test))]
#[derive(Clone, Copy)]
struct CpuSet {
    id: u32,
    group: u16,
    logical: u8,
    efficiency: u8,
    flags: u8,
}

#[cfg(any(windows, test))]
fn efficient_sets(sets: &[CpuSet], affinity: usize, defaults: &[u32]) -> Option<Vec<u32>> {
    // Windows reports higher efficiency-class values for faster processors.
    // CPU-set flags 1 and 2 (zero-based) indicate allocation and ownership.
    let allowed = |cpu: &&CpuSet| {
        cpu.group == 0
            && 1usize
                .checked_shl(cpu.logical.into())
                .is_some_and(|bit| affinity & bit != 0)
            && (cpu.flags & 0b010 == 0 || cpu.flags & 0b100 != 0)
            && (defaults.is_empty() || defaults.contains(&cpu.id))
    };
    let classes = sets.iter().filter(allowed).map(|cpu| cpu.efficiency);
    let slow = classes.clone().min()?;
    let fast = classes.max()?;
    (slow < fast).then(|| {
        sets.iter()
            .filter(allowed)
            .filter(|cpu| cpu.efficiency == slow)
            .map(|cpu| cpu.id)
            .collect()
    })
}

#[cfg(any(windows, test))]
use std::sync::atomic::{AtomicBool, Ordering};

/// CPU-set state of a newly created worker, which starts with the process default.
/// The caller serializes updates with any other changes to this worker.
#[cfg(any(windows, test))]
#[derive(Default)]
pub struct Selection(AtomicBool);

#[cfg(any(windows, test))]
impl Selection {
    pub const fn new() -> Self {
        Self(AtomicBool::new(false))
    }

    fn update(&self, background: bool, apply: impl FnOnce() -> bool) {
        if self.0.load(Ordering::Relaxed) != background && apply() {
            self.0.store(background, Ordering::Relaxed);
        }
    }
}

#[cfg(windows)]
mod windows {
    use super::{CpuSet, Selection, efficient_sets, prefers_efficient};
    use std::sync::{
        OnceLock,
        atomic::{AtomicBool, Ordering},
    };
    use windows_sys::Win32::{
        Foundation::HANDLE,
        System::{
            LibraryLoader::{GetModuleHandleA, GetProcAddress},
            SystemInformation::{
                CpuSetInformation, GetSystemCpuSetInformation, SYSTEM_CPU_SET_INFORMATION,
            },
            Threading::{
                GetActiveProcessorGroupCount, GetCurrentProcess, GetProcessAffinityMask,
                GetProcessDefaultCpuSets, SetThreadSelectedCpuSets,
            },
        },
    };

    /// A role's configuration. Unsupported topology and failed discovery use the OS default.
    pub struct Policy(Option<&'static [u32]>);

    impl Policy {
        pub fn from_env(key: &str) -> Self {
            static EFFICIENT: OnceLock<Option<Vec<u32>>> = OnceLock::new();
            if !prefers_efficient(std::env::var(key).ok().as_deref()) {
                return Self(None);
            }
            let ids = EFFICIENT.get_or_init(discover).as_deref();
            tracing::info!(key, cpu_sets = ?ids, "background worker CPU sets (none uses Windows scheduling)");
            Self(ids)
        }

        pub fn enabled(&self) -> bool {
            self.0.is_some()
        }

        /// Apply the efficient selection, or clear the worker's selection so
        /// Windows uses its process defaults for urgent work.
        ///
        /// # Safety
        /// Thread must be a live thread handle with permission to set CPU sets.
        /// Callers must own the thread's selection and serialize changes.
        pub unsafe fn select(&self, thread: HANDLE, selection: &Selection, background: bool) {
            let Some(ids) = self.0 else { return };
            let (ids, count) = if background {
                (ids.as_ptr(), ids.len() as u32)
            } else {
                (std::ptr::null(), 0)
            };
            selection.update(background, || {
                // SAFETY: the CPU-set IDs live for the call and the caller owns the handle.
                if unsafe { SetThreadSelectedCpuSets(thread, ids, count) } != 0 {
                    return true;
                }
                static WARNED: [AtomicBool; 2] = [const { AtomicBool::new(false) }; 2];
                if !WARNED[usize::from(background)].swap(true, Ordering::Relaxed) {
                    tracing::warn!(background, error = %std::io::Error::last_os_error(), "worker CPU-set selection failed");
                }
                false
            });
        }
    }

    fn discover() -> Option<Vec<u32>> {
        // SAFETY: look up Wine's marker and read the current process's scheduling metadata.
        unsafe {
            let ntdll = GetModuleHandleA(c"ntdll.dll".as_ptr().cast());
            if ntdll.is_null()
                || GetProcAddress(ntdll, c"wine_get_version".as_ptr().cast()).is_some()
                || GetActiveProcessorGroupCount() != 1
            {
                return None;
            }

            let process = GetCurrentProcess();
            let (mut affinity, mut system) = (0, 0);
            if GetProcessAffinityMask(process, &mut affinity, &mut system) == 0 {
                return None;
            }
            let mut required = 0;
            let no_defaults =
                GetProcessDefaultCpuSets(process, std::ptr::null_mut(), 0, &mut required) != 0;
            if !no_defaults && required == 0 {
                return None;
            }
            let mut defaults = vec![0; required as usize];
            if required != 0
                && GetProcessDefaultCpuSets(process, defaults.as_mut_ptr(), required, &mut required)
                    == 0
            {
                return None;
            }
            defaults.truncate(required as usize);

            let mut size = 0;
            GetSystemCpuSetInformation(std::ptr::null_mut(), 0, &mut size, process, 0);
            if size == 0 {
                return None;
            }
            let mut buffer = vec![0u64; (size as usize).div_ceil(size_of::<u64>())];
            let mut written = 0;
            if GetSystemCpuSetInformation(
                buffer.as_mut_ptr().cast(),
                size,
                &mut written,
                process,
                0,
            ) == 0
                || written > size
            {
                return None;
            }
            let bytes = std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), written as usize);
            let mut sets = Vec::new();
            let mut records = bytes;
            while !records.is_empty() {
                let size = u32::from_ne_bytes(records.get(..4)?.try_into().ok()?) as usize;
                if size < 8 {
                    return None;
                }
                let (record, rest) = records.split_at_checked(size)?;
                let kind = i32::from_ne_bytes(record[4..8].try_into().ok()?);
                if kind == CpuSetInformation {
                    if size < size_of::<SYSTEM_CPU_SET_INFORMATION>() {
                        return None;
                    }
                    let data = record
                        .as_ptr()
                        .cast::<SYSTEM_CPU_SET_INFORMATION>()
                        .read_unaligned()
                        .Anonymous
                        .CpuSet;
                    sets.push(CpuSet {
                        id: data.Id,
                        group: data.Group,
                        logical: data.LogicalProcessorIndex,
                        efficiency: data.EfficiencyClass,
                        flags: data.Anonymous1.AllFlags,
                    });
                }
                records = rest;
            }
            efficient_sets(&sets, affinity, &defaults)
        }
    }
}

#[cfg(windows)]
pub use windows::Policy;

#[cfg(test)]
mod tests {
    use super::*;

    fn cpu(id: u32, logical: u8, efficiency: u8) -> CpuSet {
        CpuSet {
            id,
            group: 0,
            logical,
            efficiency,
            flags: 0,
        }
    }

    #[test]
    fn selection_calls_windows_only_for_transitions_and_retries_failures() {
        let selection = Selection::new();
        selection.update(false, || panic!("new worker already uses default CPU sets"));
        selection.update(true, || false);
        selection.update(true, || true);
        selection.update(true, || panic!("already selected efficient CPU sets"));
        selection.update(false, || false);
        selection.update(false, || true);
        selection.update(false, || panic!("already restored default CPU sets"));
    }

    #[test]
    fn only_explicit_efficient_policy_is_enabled() {
        for value in [None, Some(""), Some("default"), Some("1"), Some("typo")] {
            assert!(!prefers_efficient(value));
        }
        assert!(prefers_efficient(Some(" Efficient ")));
    }

    #[test]
    fn chooses_allowed_efficient_ids_instead_of_processor_indices() {
        let cpus = [
            cpu(400, 0, 7),
            cpu(901, 3, 0),
            cpu(210, 8, 0),
            CpuSet {
                flags: 2,
                ..cpu(8, 5, 0)
            },
        ];
        assert_eq!(efficient_sets(&cpus, usize::MAX, &[]), Some(vec![901, 210]));
        assert_eq!(
            efficient_sets(&cpus, 0b10_1001, &[400, 901, 8, 210]),
            Some(vec![901])
        );
        assert_eq!(
            efficient_sets(&cpus, usize::MAX, &[400, 210]),
            Some(vec![210])
        );
    }

    #[test]
    fn homogeneous_or_unavailable_topologies_use_default_scheduling() {
        let cpus = [
            cpu(400, 0, 7),
            CpuSet {
                group: 1,
                ..cpu(33, 1, 0)
            },
            cpu(901, 3, 0),
        ];
        assert_eq!(efficient_sets(&cpus, 1, &[]), None);
        assert_eq!(efficient_sets(&cpus, usize::MAX, &[33, 901]), None);
        assert_eq!(efficient_sets(&[], usize::MAX, &[]), None);
    }
}

//! Minimal FFI to the ONNX Runtime C API already statically linked by
//! `sherpa-onnx-sys`. Keeping every `unsafe` call in this module lets
//! `redil-voice` run `smart-turn-v3.2-cpu.onnx` with zero extra native
//! libraries and zero symbol collisions.

#![allow(unsafe_code)]

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

use anyhow::{bail, Context, Result};

const ORT_API_VERSION: u32 = 17;
const ORT_LOGGING_LEVEL_WARNING: c_int = 2;
const ORT_ARENA_ALLOCATOR: c_int = 0;
const ORT_MEM_TYPE_DEFAULT: c_int = 0;
const ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT: c_int = 1;

// Stable function-pointer indices in `struct OrtApi` (append-only since ORT v1).
const IDX_GET_ERROR_MESSAGE: usize = 2;
const IDX_CREATE_ENV: usize = 3;
const IDX_CREATE_SESSION: usize = 7;
const IDX_RUN: usize = 9;
const IDX_CREATE_SESSION_OPTIONS: usize = 10;
const IDX_SET_INTRA_OP_NUM_THREADS: usize = 24;
const IDX_SET_INTER_OP_NUM_THREADS: usize = 25;
const IDX_CREATE_TENSOR_WITH_DATA: usize = 49;
const IDX_GET_TENSOR_MUTABLE_DATA: usize = 51;
const IDX_CREATE_CPU_MEMORY_INFO: usize = 69;
const IDX_RELEASE_ENV: usize = 92;
const IDX_RELEASE_STATUS: usize = 93;
const IDX_RELEASE_MEMORY_INFO: usize = 94;
const IDX_RELEASE_SESSION: usize = 95;
const IDX_RELEASE_VALUE: usize = 96;
const IDX_RELEASE_SESSION_OPTIONS: usize = 100;

#[repr(C)]
struct OrtApiBase {
    get_api: extern "C" fn(u32) -> *const *const c_void,
    _get_version_string: extern "C" fn() -> *const c_char,
}

enum OrtEnv {}
enum OrtStatus {}
enum OrtMemoryInfo {}
enum OrtSession {}
enum OrtValue {}
enum OrtSessionOptions {}
enum OrtRunOptions {}

type OrtStatusPtr = *mut OrtStatus;

unsafe extern "C" {
    fn OrtGetApiBase() -> *const OrtApiBase;
}

#[derive(Clone, Copy)]
struct Api(*const *const c_void);

unsafe impl Send for Api {}
unsafe impl Sync for Api {}

impl Api {
    fn get() -> Result<Self> {
        let base = unsafe { OrtGetApiBase() };
        if base.is_null() {
            bail!("OrtGetApiBase returned null");
        }
        let table = unsafe { ((*base).get_api)(ORT_API_VERSION) };
        if table.is_null() {
            bail!("ONNX Runtime does not support API version {ORT_API_VERSION}");
        }
        Ok(Self(table))
    }

    unsafe fn slot(&self, idx: usize) -> *const c_void {
        unsafe { *self.0.add(idx) }
    }

    fn check(&self, status: OrtStatusPtr, what: &str) -> Result<()> {
        if status.is_null() {
            return Ok(());
        }
        let msg = unsafe {
            let get_msg: extern "C" fn(*const OrtStatus) -> *const c_char =
                std::mem::transmute(self.slot(IDX_GET_ERROR_MESSAGE));
            let ptr = get_msg(status);
            let text = if ptr.is_null() {
                "unknown ONNX Runtime error".to_owned()
            } else {
                CStr::from_ptr(ptr).to_string_lossy().into_owned()
            };
            let release: extern "C" fn(*mut OrtStatus) =
                std::mem::transmute(self.slot(IDX_RELEASE_STATUS));
            release(status);
            text
        };
        bail!("{what}: {msg}")
    }
}

/// A loaded single-input, single-scalar-output ONNX Runtime CPU session.
pub struct Session {
    api: Api,
    env: *mut OrtEnv,
    session: *mut OrtSession,
    mem_info: *mut OrtMemoryInfo,
}

// ONNX Runtime documents `OrtSession::Run` as thread-safe for concurrent calls
// on the same session when using distinct input/output OrtValues.
unsafe impl Send for Session {}
unsafe impl Sync for Session {}

impl Session {
    pub fn load(model_path: &Path, intra_threads: i32) -> Result<Self> {
        let api = Api::get()?;
        let path_str = model_path.to_str().context("model path is not UTF-8")?;
        let c_path = CString::new(path_str).context("model path contains NUL")?;
        let log_id = CString::new("redil-voice-turn").context("static CString")?;

        let mut env: *mut OrtEnv = ptr::null_mut();
        unsafe {
            let create_env: extern "C" fn(c_int, *const c_char, *mut *mut OrtEnv) -> OrtStatusPtr =
                std::mem::transmute(api.slot(IDX_CREATE_ENV));
            api.check(create_env(ORT_LOGGING_LEVEL_WARNING, log_id.as_ptr(), &mut env), "CreateEnv")?;
        }

        let mut opts: *mut OrtSessionOptions = ptr::null_mut();
        let mut session: *mut OrtSession = ptr::null_mut();
        let mut mem_info: *mut OrtMemoryInfo = ptr::null_mut();

        let init = (|| -> Result<()> {
            unsafe {
                let create_opts: extern "C" fn(*mut *mut OrtSessionOptions) -> OrtStatusPtr =
                    std::mem::transmute(api.slot(IDX_CREATE_SESSION_OPTIONS));
                api.check(create_opts(&mut opts), "CreateSessionOptions")?;

                let set_intra: extern "C" fn(*mut OrtSessionOptions, c_int) -> OrtStatusPtr =
                    std::mem::transmute(api.slot(IDX_SET_INTRA_OP_NUM_THREADS));
                api.check(set_intra(opts, intra_threads as c_int), "SetIntraOpNumThreads")?;

                let set_inter: extern "C" fn(*mut OrtSessionOptions, c_int) -> OrtStatusPtr =
                    std::mem::transmute(api.slot(IDX_SET_INTER_OP_NUM_THREADS));
                api.check(set_inter(opts, 1), "SetInterOpNumThreads")?;

                let create_session: extern "C" fn(
                    *const OrtEnv,
                    *const c_char,
                    *const OrtSessionOptions,
                    *mut *mut OrtSession,
                ) -> OrtStatusPtr = std::mem::transmute(api.slot(IDX_CREATE_SESSION));
                api.check(create_session(env, c_path.as_ptr(), opts, &mut session), "CreateSession")?;

                let create_mem: extern "C" fn(c_int, c_int, *mut *mut OrtMemoryInfo) -> OrtStatusPtr =
                    std::mem::transmute(api.slot(IDX_CREATE_CPU_MEMORY_INFO));
                api.check(create_mem(ORT_ARENA_ALLOCATOR, ORT_MEM_TYPE_DEFAULT, &mut mem_info), "CreateCpuMemoryInfo")?;
            }
            Ok(())
        })();

        unsafe {
            if !opts.is_null() {
                let release_opts: extern "C" fn(*mut OrtSessionOptions) =
                    std::mem::transmute(api.slot(IDX_RELEASE_SESSION_OPTIONS));
                release_opts(opts);
            }
        }

        if let Err(err) = init {
            unsafe {
                if !mem_info.is_null() {
                    let release: extern "C" fn(*mut OrtMemoryInfo) =
                        std::mem::transmute(api.slot(IDX_RELEASE_MEMORY_INFO));
                    release(mem_info);
                }
                if !session.is_null() {
                    let release: extern "C" fn(*mut OrtSession) =
                        std::mem::transmute(api.slot(IDX_RELEASE_SESSION));
                    release(session);
                }
                if !env.is_null() {
                    let release: extern "C" fn(*mut OrtEnv) =
                        std::mem::transmute(api.slot(IDX_RELEASE_ENV));
                    release(env);
                }
            }
            return Err(err);
        }

        Ok(Self { api, env, session, mem_info })
    }

    /// Runs a float32 tensor with `shape` into `input_name` and returns the
    /// first float32 scalar from `output_name`.
    pub fn run_f32_scalar(&self, input_name: &str, output_name: &str, shape: &[i64], data: &[f32]) -> Result<f32> {
        let c_in = CString::new(input_name).context("input name contains NUL")?;
        let c_out = CString::new(output_name).context("output name contains NUL")?;
        let mut input_val: *mut OrtValue = ptr::null_mut();
        let mut output_val: *mut OrtValue = ptr::null_mut();

        let res = (|| -> Result<f32> {
            unsafe {
                let create_tensor: extern "C" fn(
                    *const OrtMemoryInfo,
                    *mut c_void,
                    usize,
                    *const i64,
                    usize,
                    c_int,
                    *mut *mut OrtValue,
                ) -> OrtStatusPtr = std::mem::transmute(self.api.slot(IDX_CREATE_TENSOR_WITH_DATA));
                self.api.check(
                    create_tensor(
                        self.mem_info,
                        data.as_ptr().cast_mut().cast::<c_void>(),
                        std::mem::size_of_val(data),
                        shape.as_ptr(),
                        shape.len(),
                        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
                        &mut input_val,
                    ),
                    "CreateTensorWithDataAsOrtValue",
                )?;

                let in_names = [c_in.as_ptr()];
                let inputs = [input_val as *const OrtValue];
                let out_names = [c_out.as_ptr()];
                let mut outputs = [ptr::null_mut::<OrtValue>()];

                let run: extern "C" fn(
                    *mut OrtSession,
                    *const OrtRunOptions,
                    *const *const c_char,
                    *const *const OrtValue,
                    usize,
                    *const *const c_char,
                    usize,
                    *mut *mut OrtValue,
                ) -> OrtStatusPtr = std::mem::transmute(self.api.slot(IDX_RUN));
                self.api.check(
                    run(self.session, ptr::null(), in_names.as_ptr(), inputs.as_ptr(), 1, out_names.as_ptr(), 1, outputs.as_mut_ptr()),
                    "Run",
                )?;
                output_val = outputs[0];

                let mut out_ptr: *mut c_void = ptr::null_mut();
                let get_data: extern "C" fn(*mut OrtValue, *mut *mut c_void) -> OrtStatusPtr =
                    std::mem::transmute(self.api.slot(IDX_GET_TENSOR_MUTABLE_DATA));
                self.api.check(get_data(output_val, &mut out_ptr), "GetTensorMutableData")?;
                if out_ptr.is_null() {
                    bail!("GetTensorMutableData returned null");
                }
                Ok(*out_ptr.cast::<f32>())
            }
        })();

        unsafe {
            let release_val: extern "C" fn(*mut OrtValue) =
                std::mem::transmute(self.api.slot(IDX_RELEASE_VALUE));
            if !output_val.is_null() {
                release_val(output_val);
            }
            if !input_val.is_null() {
                release_val(input_val);
            }
        }

        res
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        unsafe {
            let release_mem: extern "C" fn(*mut OrtMemoryInfo) =
                std::mem::transmute(self.api.slot(IDX_RELEASE_MEMORY_INFO));
            release_mem(self.mem_info);
            let release_sess: extern "C" fn(*mut OrtSession) =
                std::mem::transmute(self.api.slot(IDX_RELEASE_SESSION));
            release_sess(self.session);
            let release_env: extern "C" fn(*mut OrtEnv) =
                std::mem::transmute(self.api.slot(IDX_RELEASE_ENV));
            release_env(self.env);
        }
    }
}

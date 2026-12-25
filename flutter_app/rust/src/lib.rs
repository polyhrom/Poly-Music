pub mod api;
mod discord_rpc;
mod frb_generated;
mod local_tags;
mod win_audio_imp;

/// "POLYFRB:<hash>;" in the binary — checked by tool/release.sh.
#[used]
#[no_mangle]
pub static POLY_FRB_STAMP: [u8; concat!("POLYFRB:", env!("POLY_FRB_HASH"), ";").len()] =
    *concat_bytes_stamp();

const fn concat_bytes_stamp() -> &'static [u8; concat!("POLYFRB:", env!("POLY_FRB_HASH"), ";").len()] {
    match concat!("POLYFRB:", env!("POLY_FRB_HASH"), ";").as_bytes().first_chunk() {
        Some(b) => b,
        None => panic!(),
    }
}

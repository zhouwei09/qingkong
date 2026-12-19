use std::time::Instant;

use qingkong_core::fec::{VideoRxAssembler, VideoTxFec};
use qingkong_core::protocol::{ChannelType, VideoFecParityHeader, VideoSliceHeader};

#[test]
fn fec_parity_arriving_before_first_slice_recovers_missing_slice() {
    let now = Instant::now();
    // 1800 bytes => 2 slices (k=2), 15% parity => m=1
    let frame_data: Vec<u8> = (0..1800).map(|i| ((i * 17 + 3) & 0xFF) as u8).collect();
    let mut tx = VideoTxFec::new(15);
    let mut rx = VideoRxAssembler::new();

    let (fid, packets) = tx.packetize_frame(2, false, 42_000, &frame_data, now);
    let mut slices = Vec::new();
    let mut parities = Vec::new();
    for (ch, pl) in packets {
        match ch {
            ChannelType::VideoSlice => slices.push(pl),
            ChannelType::VideoFecParity => parities.push(pl),
            _ => {}
        }
    }
    assert_eq!(slices.len(), 2);
    assert_eq!(parities.len(), 1);

    // Simulate UDP reordering + loss: parity arrives BEFORE slice 1, while slice 0 is dropped.
    let (fh, fdata) = VideoFecParityHeader::decode(&parities[0]).unwrap();
    assert!(rx.on_fec_parity(fh, fdata, now).is_none());

    let (sh1, sdata1) = VideoSliceHeader::decode(&slices[1]).unwrap();
    let assembled = rx
        .on_slice(sh1, sdata1, now)
        .expect("FEC parity buffered before first slice must recover missing slice 0");

    assert_eq!(assembled.frame_id, fid);
    assert_eq!(assembled.data, frame_data);
    assert_eq!(rx.fec_recovered_count, 1);
}

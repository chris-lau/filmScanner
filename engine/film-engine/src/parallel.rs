use std::thread;

/// Splits a mutable slice of output rows across available CPU cores using `std::thread::scope`.
/// Zero external dependencies and deterministic ordering.
pub fn parallel_for_rows<T, F>(out: &mut [T], row_stride: usize, f: F)
where
    T: Send,
    F: Fn(usize, &mut [T]) + Sync,
{
    if out.is_empty() || row_stride == 0 {
        return;
    }
    let total_rows = out.len() / row_stride;
    let threads = thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(total_rows.max(1));

    if threads <= 1 || total_rows < 32 {
        for (y, row) in out.chunks_exact_mut(row_stride).enumerate() {
            f(y, row);
        }
        return;
    }

    let rows_per_chunk = (total_rows + threads - 1) / threads;
    let elems_per_chunk = rows_per_chunk * row_stride;

    thread::scope(|s| {
        for (chunk_idx, chunk) in out.chunks_mut(elems_per_chunk).enumerate() {
            let start_y = chunk_idx * rows_per_chunk;
            let func = &f;
            s.spawn(move || {
                for (local_y, row) in chunk.chunks_exact_mut(row_stride).enumerate() {
                    func(start_y + local_y, row);
                }
            });
        }
    });
}

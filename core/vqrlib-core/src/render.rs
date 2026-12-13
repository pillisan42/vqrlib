//! Turning QR module matrices into pixel buffers a UI can blit.

use crate::error::Result;

/// A rendered QR image plus the geometry that produced it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RenderedImage {
    pub width: u32,
    pub height: u32,
    /// Bytes per pixel: 4 for RGBA, 1 for grayscale.
    pub channels: u32,
    /// Row-major, `width * height * channels` bytes. RGBA is **not** premultiplied.
    pub bytes: Vec<u8>,
    /// Modules per side of the QR code itself, excluding the quiet zone.
    pub modules: u32,
    /// Quiet zone in modules on each side.
    pub quiet_zone: u32,
    /// Pixels per module.
    pub scale: u32,
}

impl RenderedImage {
    /// Total buffer length in bytes.
    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    /// True when nothing was rendered.
    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }
}

/// Edge length, in pixels, of a rendered QR: modules plus a quiet zone on each side.
pub fn rendered_edge(modules: u32, quiet_zone: u32, scale: u32) -> u32 {
    (modules + 2 * quiet_zone) * scale
}

/// Renders a module matrix (`true` = dark) into an RGBA8888 buffer with a quiet zone.
pub fn render_matrix_rgba(
    matrix: &[Vec<bool>],
    scale: u32,
    quiet_zone: u32,
) -> Result<RenderedImage> {
    let modules = matrix.len() as u32;
    if modules == 0 || matrix.iter().any(|row| row.len() != modules as usize) {
        return Err(crate::Error::Config(
            "matrix must be square and non-empty".into(),
        ));
    }
    let scale = scale.max(1);
    let edge = rendered_edge(modules, quiet_zone, scale);

    let mut bytes = vec![0xFFu8; (edge as usize) * (edge as usize) * 4];
    for my in 0..modules {
        for mx in 0..modules {
            if !matrix[my as usize][mx as usize] {
                continue; // white already fills the canvas
            }
            let x0 = (quiet_zone + mx) * scale;
            let y0 = (quiet_zone + my) * scale;
            for py in y0..y0 + scale {
                let row = (py as usize) * (edge as usize) * 4;
                for px in x0..x0 + scale {
                    let i = row + (px as usize) * 4;
                    bytes[i] = 0x00;
                    bytes[i + 1] = 0x00;
                    bytes[i + 2] = 0x00;
                    bytes[i + 3] = 0xFF;
                }
            }
        }
    }

    Ok(RenderedImage {
        width: edge,
        height: edge,
        channels: 4,
        bytes,
        modules,
        quiet_zone,
        scale,
    })
}

/// Renders a module matrix into an 8-bit grayscale buffer — the exact layout
/// [`Receiver::push_gray`] expects.
pub fn render_matrix_gray(
    matrix: &[Vec<bool>],
    scale: u32,
    quiet_zone: u32,
) -> Result<RenderedImage> {
    let modules = matrix.len() as u32;
    if modules == 0 || matrix.iter().any(|row| row.len() != modules as usize) {
        return Err(crate::Error::Config(
            "matrix must be square and non-empty".into(),
        ));
    }
    let scale = scale.max(1);
    let edge = rendered_edge(modules, quiet_zone, scale);

    let mut bytes = vec![0xFFu8; (edge as usize) * (edge as usize)];
    for my in 0..modules {
        for mx in 0..modules {
            if !matrix[my as usize][mx as usize] {
                continue;
            }
            let x0 = (quiet_zone + mx) * scale;
            let y0 = (quiet_zone + my) * scale;
            for py in y0..y0 + scale {
                let row = (py as usize) * (edge as usize);
                for px in x0..x0 + scale {
                    bytes[row + px as usize] = 0x00;
                }
            }
        }
    }

    Ok(RenderedImage {
        width: edge,
        height: edge,
        channels: 1,
        bytes,
        modules,
        quiet_zone,
        scale,
    })
}

/// Area-averaged downscale of a grayscale buffer.
///
/// Only shrink; if the target is not smaller the source is returned unchanged.
/// Area averaging (not nearest neighbour) because nearest neighbour on a QR code can
/// land a sample between two modules and flip it.
pub fn downscale_gray(
    src: &[u8],
    width: u32,
    height: u32,
    target_width: u32,
) -> (u32, u32, Vec<u8>) {
    if target_width == 0 || width <= target_width || width == 0 || height == 0 {
        return (width, height, src.to_vec());
    }
    let target_height = ((height as f64 * target_width as f64 / width as f64).round() as u32).max(1);
    let sx = width as f64 / target_width as f64;
    let sy = height as f64 / target_height as f64;

    let mut out = vec![0u8; (target_width * target_height) as usize];
    for ty in 0..target_height as usize {
        let y0 = (ty as f64 * sy).floor() as usize;
        let y1 = (((ty + 1) as f64 * sy).ceil() as usize).min(height as usize).max(y0 + 1);
        for tx in 0..target_width as usize {
            let x0 = (tx as f64 * sx).floor() as usize;
            let x1 = (((tx + 1) as f64 * sx).ceil() as usize).min(width as usize).max(x0 + 1);
            let mut sum = 0u64;
            let mut n = 0u64;
            for sy_i in y0..y1 {
                let row = sy_i * width as usize;
                for sx_i in x0..x1 {
                    sum += src[row + sx_i] as u64;
                    n += 1;
                }
            }
            out[ty * target_width as usize + tx] = if n == 0 { 255 } else { (sum / n) as u8 };
        }
    }
    (target_width, target_height, out)
}

/// PNG-encodes a rendered image. Handy for `Image.memory(...)` in Flutter or
/// `new Image(bytes)` in JavaFX.
pub fn to_png(img: &RenderedImage) -> Result<Vec<u8>> {
    let dynamic = match img.channels {
        4 => {
            let buf =
                image::RgbaImage::from_raw(img.width, img.height, img.bytes.clone()).ok_or_else(
                    || crate::Error::Image("rgba buffer length mismatch".into()),
                )?;
            image::DynamicImage::ImageRgba8(buf)
        }
        1 => {
            let buf =
                image::GrayImage::from_raw(img.width, img.height, img.bytes.clone()).ok_or_else(
                    || crate::Error::Image("gray buffer length mismatch".into()),
                )?;
            image::DynamicImage::ImageLuma8(buf)
        }
        c => return Err(crate::Error::Config(format!("unsupported channel count {c}"))),
    };

    let mut out = Vec::new();
    dynamic.write_to(&mut std::io::Cursor::new(&mut out), image::ImageFormat::Png)?;
    Ok(out)
}

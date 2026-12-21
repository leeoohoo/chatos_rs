use super::{screenshot_error, DesktopImage, MAXIMUM_PIXELS, MAXIMUM_PNG_BYTES};
use std::ptr::{null_mut, NonNull};
use windows_sys::Win32::{
    Graphics::Gdi::{
        BitBlt, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GdiFlush, GetDC,
        ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS,
        HBITMAP, HDC, HGDIOBJ, SRCCOPY,
    },
    UI::WindowsAndMessaging::{
        GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
        SM_YVIRTUALSCREEN,
    },
};

// GDI handles stay on the capture worker and are released on every error path.
struct CaptureResources {
    desktop: HDC,
    memory: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
}

impl Drop for CaptureResources {
    fn drop(&mut self) {
        unsafe {
            if !self.previous.is_null() {
                SelectObject(self.memory, self.previous);
            }
            if !self.bitmap.is_null() {
                DeleteObject(self.bitmap);
            }
            if !self.memory.is_null() {
                DeleteDC(self.memory);
            }
            if !self.desktop.is_null() {
                ReleaseDC(null_mut(), self.desktop);
            }
        }
    }
}

pub(super) fn capture_desktop() -> Result<DesktopImage, String> {
    let (x, y, width, height) = unsafe {
        (
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
            GetSystemMetrics(SM_CXVIRTUALSCREEN),
            GetSystemMetrics(SM_CYVIRTUALSCREEN),
        )
    };
    if width <= 0
        || height <= 0
        || width > 32_768
        || height > 32_768
        || width as u64 * height as u64 > MAXIMUM_PIXELS
    {
        return Err("屏幕分辨率超出截图范围。".into());
    }
    let mut resources = CaptureResources {
        desktop: unsafe { GetDC(null_mut()) },
        memory: null_mut(),
        bitmap: null_mut(),
        previous: null_mut(),
    };
    if resources.desktop.is_null() {
        return Err(screenshot_error());
    }
    resources.memory = unsafe { CreateCompatibleDC(resources.desktop) };
    if resources.memory.is_null() {
        return Err(screenshot_error());
    }
    let mut information: BITMAPINFO = unsafe { std::mem::zeroed() };
    information.bmiHeader = BITMAPINFOHEADER {
        biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: width,
        biHeight: -height,
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB,
        ..Default::default()
    };
    let mut pixels = null_mut();
    resources.bitmap = unsafe {
        CreateDIBSection(
            resources.desktop,
            &information,
            DIB_RGB_COLORS,
            &mut pixels,
            null_mut(),
            0,
        )
    };
    let pixels = NonNull::new(pixels.cast::<u8>()).ok_or_else(screenshot_error)?;
    if resources.bitmap.is_null() {
        return Err(screenshot_error());
    }
    resources.previous = unsafe { SelectObject(resources.memory, resources.bitmap) };
    if resources.previous.is_null() || resources.previous as isize == -1 {
        resources.previous = null_mut();
        return Err(screenshot_error());
    }
    if unsafe {
        BitBlt(
            resources.memory,
            0,
            0,
            width,
            height,
            resources.desktop,
            x,
            y,
            SRCCOPY | CAPTUREBLT,
        )
    } == 0
    {
        return Err(screenshot_error());
    }
    if unsafe { GdiFlush() } == 0 {
        return Err(screenshot_error());
    }
    let length = width as usize * height as usize * 4;
    let bgra = unsafe { std::slice::from_raw_parts(pixels.as_ptr(), length) };
    let mut rgba = Vec::with_capacity(length);
    for pixel in bgra.chunks_exact(4) {
        rgba.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 255]);
    }
    let mut png = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut png, width as u32, height as u32);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder
            .write_header()
            .and_then(|mut writer| writer.write_image_data(&rgba))
            .map_err(|_| screenshot_error())?;
    }
    if png.len() > MAXIMUM_PNG_BYTES {
        return Err("截图过大，请降低屏幕分辨率后重试。".into());
    }
    Ok(DesktopImage {
        x,
        y,
        width: width as u32,
        height: height as u32,
        png,
    })
}

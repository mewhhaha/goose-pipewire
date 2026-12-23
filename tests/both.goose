// Captures a screen and sound in one loop, on two connections.
import std;
import os;
import pipewire.sys;
import pipewire.connection;
import pipewire.stream;

fn main() {
    var video = pipewire::Connection {};
    var screen = pipewire::Stream {};
    var audio = pipewire::Connection {};
    var sound = pipewire::Stream {};
    let argv = args();
    assert(pipewire::connect(video, "", "goose-both") && pipewire::connect(audio, "", "goose-both"));
    assert(pipewire::capture_video(video, screen, pipewire::VideoRequest { target: argv[1] }));
    assert(pipewire::capture_audio(audio, sound, pipewire::AudioRequest { target: argv[2] }));
    var frame = pipewire::Frame {};
    var frames: i64 = 0;
    var samples: f32[>..] = [];
    let start = clock_ns();
    while clock_ns() - start < 4000000000 && (frames < 50 || samples.len < 96000) {
        let fds: i32[4] = [video.fd, screen.wake_fd, audio.fd, sound.wake_fd];
        let _ = pipewire::sys_wait(fds, 100);
        let a = pipewire::next_frame(video, screen, frame, 0);
        let b = pipewire::next_audio(audio, sound, samples, 0);
        assert(a != pipewire::Wait.Failed && b != pipewire::Wait.Failed);
        if a == pipewire::Wait.Ready { frames += 1; }
    }
    // The sound must have no gap, whatever the frames did.
    var first: i64 = 0;
    while first < samples.len && samples[first] == 0.0 { first += 2; }
    var gaps: i64 = 0;
    var i = first + 2;
    while i < samples.len {
        let step = (samples[i] - samples[i - 2]) * 65536.0;
        if step != 1.0 && step != -32767.0 { gaps += 1; }
        i += 2;
    }
    print(if frames >= 50 && samples.len >= 96000 && gaps == 0 { "ok" } else { "failed" });
    print(frames, " frames, ", samples.len / 2, " samples, ", gaps, " gaps");
}

// Independent producer for the tests, built on libpipewire: a driving
// Video/Source or Audio/Source whose every byte is predictable.
#include <spa/param/audio/format-utils.h>
#include <spa/param/video/format-utils.h>
#include <pipewire/pipewire.h>
#include <signal.h>

struct data {
	struct pw_main_loop *loop;
	struct pw_stream *stream;
	struct spa_source *timer;
	struct spa_hook hook;
	int video, w, h, ch, shrink, same;
	uint32_t seq;
	uint32_t pos;
};

static void on_process(void *u)
{
	struct data *d = u;
	struct pw_buffer *b = pw_stream_dequeue_buffer(d->stream);
	if (!b) return;
	struct spa_buffer *buf = b->buffer;
	uint8_t *p = buf->datas[0].data;
	if (d->video) {
		struct spa_meta_header *h = spa_buffer_find_meta_data(buf, SPA_META_Header, sizeof(*h));
		if (h) { h->pts = d->seq * 1000; h->flags = 0; h->seq = d->seq; h->dts_offset = 0; }
		struct spa_meta_region *c = spa_buffer_find_meta_data(buf, SPA_META_VideoCrop, sizeof(*c));
		if (c) c->region = SPA_REGION(2, 1, d->w - 4, d->h - 2);
		int stride = d->w * 4 + 32;
		for (int y = 0; y < d->h; y++)
			for (int x = 0; x < d->w * 4; x++)
				p[y * stride + x] = (uint8_t)(d->seq * 7 + x + y * 3);
		memcpy(p, &d->seq, 4);
		buf->datas[0].chunk->offset = 0;
		buf->datas[0].chunk->size = stride * d->h;
		buf->datas[0].chunk->stride = stride;
	} else {
		uint32_t n = buf->datas[0].maxsize / (4 * d->ch);
		if (b->requested && b->requested < n) n = b->requested;
		float *f = (float *)p;
		for (uint32_t i = 0; i < n; i++, d->pos++)
			for (int c = 0; c < d->ch; c++)
				*f++ = (float)((d->pos % 32768) / 65536.0) * (c % 2 && !d->same ? -1 : 1);
		buf->datas[0].chunk->offset = 0;
		buf->datas[0].chunk->size = n * 4 * d->ch;
		buf->datas[0].chunk->stride = 4 * d->ch;
	}
	d->seq++;
	pw_stream_queue_buffer(d->stream, b);
}
static const struct spa_pod *video_format(struct spa_pod_builder *b, int w, int h)
{
	return spa_pod_builder_add_object(b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
		SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
		SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
		SPA_FORMAT_VIDEO_format, SPA_POD_Id(SPA_VIDEO_FORMAT_BGRx),
		SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(w, h)),
		SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
		SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction(
			&SPA_FRACTION(50, 1), &SPA_FRACTION(1, 1), &SPA_FRACTION(50, 1)));
}
static void on_timeout(void *u, uint64_t n) 
{
	struct data *d = u;
	/* Like a window that is resized while it is captured. */
	if (d->shrink && d->seq >= 20) {
		uint8_t m[1024];
		struct spa_pod_builder b = SPA_POD_BUILDER_INIT(m, sizeof m);
		const struct spa_pod *p[1] = { video_format(&b, 160, 120) };
		d->shrink = 0;
		pw_stream_update_params(d->stream, p, 1);
		return;
	}
	pw_stream_trigger_process(d->stream);
}
static void on_state(void *u, enum pw_stream_state o, enum pw_stream_state s, const char *e)
{
	struct data *d = u;
	fprintf(stderr, "source %s %s\n", pw_stream_state_as_string(s), e ? e : "");
	if (s == PW_STREAM_STATE_PAUSED) { printf("%u\n", pw_stream_get_node_id(d->stream)); fflush(stdout); }
	if (!d->video) return;
	struct timespec t = {0, s == PW_STREAM_STATE_STREAMING ? 1 : 0}, i = {0, 20000000};
	pw_loop_update_timer(pw_main_loop_get_loop(d->loop), d->timer, &t, &i, false);
}
static void on_param(void *u, uint32_t id, const struct spa_pod *param)
{
	struct data *d = u;
	if (!param || id != SPA_PARAM_Format || !d->video) return;
	struct spa_video_info_raw i;
	spa_format_video_raw_parse(param, &i);
	d->w = i.size.width; d->h = i.size.height;
	uint8_t m[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(m, sizeof m);
	const struct spa_pod *ps[3];
	int stride = d->w * 4 + 32;
	ps[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
		SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 16),
		SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
		SPA_PARAM_BUFFERS_size, SPA_POD_Int(stride * d->h),
		SPA_PARAM_BUFFERS_stride, SPA_POD_Int(stride));
	ps[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
		SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
		SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header)));
	ps[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
		SPA_PARAM_META_type, SPA_POD_Id(SPA_META_VideoCrop),
		SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_region)));
	pw_stream_update_params(d->stream, ps, 3);
}
static const struct pw_stream_events events = {
	PW_VERSION_STREAM_EVENTS, .process = on_process, .state_changed = on_state, .param_changed = on_param };
static void quit(void *u, int s) { pw_main_loop_quit(((struct data *)u)->loop); }

int main(int argc, char **argv)
{
	struct data d = {0};
	pw_init(&argc, &argv);
	d.video = !strcmp(argv[1], "video");
	d.shrink = argc > 3 && !strcmp(argv[3], "shrink");
	d.same = argc > 3 && !strcmp(argv[3], "same");
	int large = argc > 3 && !strcmp(argv[3], "4k");
	d.w = large ? 3840 : 320; d.h = large ? 2160 : 200; d.ch = 2;
	d.loop = pw_main_loop_new(NULL);
	struct pw_loop *l = pw_main_loop_get_loop(d.loop);
	pw_loop_add_signal(l, SIGTERM, quit, &d);
	d.timer = pw_loop_add_timer(l, on_timeout, &d);
	struct pw_properties *pr = pw_properties_new(PW_KEY_NODE_NAME, argv[2],
		PW_KEY_MEDIA_CLASS, d.video ? "Video/Source" : "Audio/Source", NULL);
	d.stream = pw_stream_new_simple(l, argv[2], pr, &events, &d);
	uint8_t m[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(m, sizeof m);
	const struct spa_pod *p[1];
	if (d.video)
		p[0] = video_format(&b, d.w, d.h);
	else
		p[0] = spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat,
			&SPA_AUDIO_INFO_RAW_INIT(.format = SPA_AUDIO_FORMAT_F32, .channels = d.ch, .rate = 48000,
				.position = {SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR}));
	pw_stream_connect(d.stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
		(d.video ? PW_STREAM_FLAG_DRIVER : 0) | PW_STREAM_FLAG_MAP_BUFFERS, p, 1);
	pw_main_loop_run(d.loop);
	return 0;
}

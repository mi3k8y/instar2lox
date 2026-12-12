// instar2lox - local object detection for camera snapshots.
//
// Reads one or more JPEG files, runs the NanoDet-m object detector (COCO, 80
// classes) with the ncnn inference library on the CPU and prints the result as
// one JSON document on stdout. Built as a fully static binary, so it runs on a
// LoxBerry without any additional package.
//
// Large images are analysed twice: once as a whole and once cut into
// overlapping tiles, because a person 15 m away from a wide-angle camera is
// only a few pixels tall after the whole frame is scaled down to 320 px.
//
// The post-processing (distribution focal loss decoding, NMS) follows the
// NanoDet example of ncnn (Copyright 2020 Tencent, BSD-3-Clause).
//
// With --ref every object also gets a "change" value: the share of its box
// that differs from a reference image of the same camera taken while nothing
// was going on. A shrub that looks like a person is in both images and gets a
// low value; somebody who walked into the view gets a high one.
//
// Usage: i2l-detect --model DIR [--threshold 0.40] [--tiles auto|on|off]
//                   [--ref idle.jpg] [--threads N] [--selftest] image.jpg [image.jpg ...]

#include "net.h"
#include "layer.h"

#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_NO_STDIO_WARNINGS
#include "stb_image.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <algorithm>
#include <string>
#include <vector>

struct Object
{
    float x0, y0, x1, y1;
    int label;
    float prob;
    float change;    // 0..1 share of the box that differs from the reference, -1 = unknown
};

static const char* CLASS_NAMES[] = {
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush"
};

// Groups reported to Loxone. Everything else (benches, potted plants, ...) is ignored.
static const char* group_of(int label)
{
    if (label == 0) return "person";
    if (label == 1 || label == 2 || label == 3 || label == 5 || label == 7) return "vehicle";
    if (label >= 14 && label <= 23) return "animal";
    return 0;
}

static double now_ms()
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1000000.0;
}

static float area(const Object& a)
{
    float w = a.x1 - a.x0, h = a.y1 - a.y0;
    return (w > 0 && h > 0) ? w * h : 0.f;
}

static float inter(const Object& a, const Object& b)
{
    float w = std::min(a.x1, b.x1) - std::max(a.x0, b.x0);
    float h = std::min(a.y1, b.y1) - std::max(a.y0, b.y0);
    return (w > 0 && h > 0) ? w * h : 0.f;
}

static bool by_prob(const Object& a, const Object& b) { return a.prob > b.prob; }

// Greedy NMS. With merge_tiles also drops a box that lies mostly inside a
// stronger box of the same group - the half of a person cut by a tile border.
static void nms(std::vector<Object>& objs, float iou_thr, bool merge_tiles)
{
    std::sort(objs.begin(), objs.end(), by_prob);
    std::vector<Object> keep;
    for (size_t i = 0; i < objs.size(); i++)
    {
        const Object& a = objs[i];
        bool drop = false;
        for (size_t j = 0; j < keep.size() && !drop; j++)
        {
            const Object& b = keep[j];
            if (merge_tiles ? (group_of(a.label) != group_of(b.label)) : (a.label != b.label)) continue;
            float in = inter(a, b);
            float un = area(a) + area(b) - in;
            if (un > 0 && in / un > iou_thr) drop = true;
            float mn = std::min(area(a), area(b));
            if (merge_tiles && mn > 0 && in / mn > 0.7f) drop = true;
        }
        if (!drop) keep.push_back(a);
    }
    objs.swap(keep);
}

static void generate_proposals(const ncnn::Mat& cls_pred, const ncnn::Mat& dis_pred, int stride,
                               const ncnn::Mat& in_pad, float prob_threshold, std::vector<Object>& objects)
{
    const int num_grid = cls_pred.h;
    int num_grid_x, num_grid_y;
    if (in_pad.w > in_pad.h) { num_grid_x = in_pad.w / stride; num_grid_y = num_grid / num_grid_x; }
    else                     { num_grid_y = in_pad.h / stride; num_grid_x = num_grid / num_grid_y; }

    const int num_class = cls_pred.w;
    const int reg_max_1 = dis_pred.w / 4;

    for (int i = 0; i < num_grid_y; i++)
    {
        for (int j = 0; j < num_grid_x; j++)
        {
            const int idx = i * num_grid_x + j;
            const float* scores = cls_pred.row(idx);
            int label = -1;
            float score = -FLT_MAX;
            for (int k = 0; k < num_class; k++)
            {
                if (scores[k] > score) { label = k; score = scores[k]; }
            }
            if (score < prob_threshold || !group_of(label)) continue;

            // Each box side is a discrete distribution over reg_max_1 bins.
            const float* dis = dis_pred.row(idx);
            float ltrb[4];
            for (int k = 0; k < 4; k++)
            {
                const float* d = dis + k * reg_max_1;
                float mx = -FLT_MAX;
                for (int l = 0; l < reg_max_1; l++) mx = std::max(mx, d[l]);
                float sum = 0.f, acc = 0.f;
                for (int l = 0; l < reg_max_1; l++)
                {
                    float e = expf(d[l] - mx);
                    sum += e; acc += l * e;
                }
                ltrb[k] = acc / sum * stride;
            }
            float cx = (j + 0.5f) * stride;
            float cy = (i + 0.5f) * stride;
            Object o;
            o.x0 = cx - ltrb[0]; o.y0 = cy - ltrb[1];
            o.x1 = cx + ltrb[2]; o.y1 = cy + ltrb[3];
            o.label = label; o.prob = score; o.change = -1.f;
            objects.push_back(o);
        }
    }
}

// Runs the detector on one region of the RGB image and appends the objects in
// full-image coordinates.
static int detect_region(ncnn::Net& net, const unsigned char* rgb, int img_w, int img_h,
                         int rx, int ry, int rw, int rh, float thr, std::vector<Object>& out)
{
    const int target = 320;
    int w = rw, h = rh;
    float scale;
    if (w > h) { scale = (float)target / w; w = target; h = std::max(1, (int)(h * scale)); }
    else       { scale = (float)target / h; h = target; w = std::max(1, (int)(w * scale)); }

    ncnn::Mat in = ncnn::Mat::from_pixels_roi_resize(rgb, ncnn::Mat::PIXEL_RGB2BGR, img_w, img_h, rx, ry, rw, rh, w, h);
    int wpad = (w + 31) / 32 * 32 - w;
    int hpad = (h + 31) / 32 * 32 - h;
    ncnn::Mat in_pad;
    ncnn::copy_make_border(in, in_pad, hpad / 2, hpad - hpad / 2, wpad / 2, wpad - wpad / 2, ncnn::BORDER_CONSTANT, 0.f);

    const float mean_vals[3] = {103.53f, 116.28f, 123.675f};
    const float norm_vals[3] = {0.017429f, 0.017507f, 0.017125f};
    in_pad.substract_mean_normalize(mean_vals, norm_vals);

    ncnn::Extractor ex = net.create_extractor();
    if (ex.input("input.1", in_pad)) return -1;

    static const char* CLS[3] = {"792", "814", "836"};
    static const char* DIS[3] = {"795", "817", "839"};
    static const int STRIDE[3] = {8, 16, 32};
    std::vector<Object> props;
    for (int s = 0; s < 3; s++)
    {
        ncnn::Mat cls_pred, dis_pred;
        if (ex.extract(CLS[s], cls_pred) || ex.extract(DIS[s], dis_pred)) return -1;
        generate_proposals(cls_pred, dis_pred, STRIDE[s], in_pad, thr, props);
    }
    nms(props, 0.5f, false);
    for (size_t i = 0; i < props.size(); i++)
    {
        Object o = props[i];
        o.x0 = (o.x0 - wpad / 2) / scale + rx; o.y0 = (o.y0 - hpad / 2) / scale + ry;
        o.x1 = (o.x1 - wpad / 2) / scale + rx; o.y1 = (o.y1 - hpad / 2) / scale + ry;
        o.x0 = std::max(std::min(o.x0, (float)(img_w - 1)), 0.f);
        o.y0 = std::max(std::min(o.y0, (float)(img_h - 1)), 0.f);
        o.x1 = std::max(std::min(o.x1, (float)(img_w - 1)), 0.f);
        o.y1 = std::max(std::min(o.y1, (float)(img_h - 1)), 0.f);
        if (o.x1 - o.x0 < 2 || o.y1 - o.y0 < 2) continue;
        out.push_back(o);
    }
    return 0;
}

static int detect_image(ncnn::Net& net, const unsigned char* rgb, int w, int h, float thr, int tiles,
                        std::vector<Object>& objs, int& regions)
{
    regions = 0;
    if (detect_region(net, rgb, w, h, 0, 0, w, h, thr, objs)) return -1;
    regions++;
    bool do_tiles = tiles == 1 || (tiles == 2 && w >= 1000);
    if (do_tiles)
    {
        const int cols = 3, rows = 2;
        const float ov = 0.25f;
        int tw = (int)(w / (cols - (cols - 1) * ov));
        int th = (int)(h / (rows - (rows - 1) * ov));
        for (int r = 0; r < rows; r++)
        {
            for (int c = 0; c < cols; c++)
            {
                int x = (cols > 1) ? (int)((float)(w - tw) * c / (cols - 1)) : 0;
                int y = (rows > 1) ? (int)((float)(h - th) * r / (rows - 1)) : 0;
                if (detect_region(net, rgb, w, h, x, y, tw, th, thr, objs)) return -1;
                regions++;
            }
        }
    }
    nms(objs, 0.5f, true);
    return 0;
}

// Share (0..1) of the box that looks different in the reference image.
// The box is cut into up to 8 x 8 cells and the mean brightness of each cell is
// compared. Before that the reference is matched to the brightness and contrast
// of the current box, so daylight, exposure and the day/night gain do not count
// as a change, and averaging over a cell hides leaves moving in the wind.
// Returns -1 when the box is too small to judge.
static float box_change(const unsigned char* cur, const unsigned char* ref, int w, int h, const Object& o)
{
    int bx = (int)o.x0, by = (int)o.y0;
    int bw = (int)(o.x1 - o.x0), bh = (int)(o.y1 - o.y0);
    if (bx < 0) bx = 0;
    if (by < 0) by = 0;
    if (bx + bw > w) bw = w - bx;
    if (by + bh > h) bh = h - by;
    int gx = std::min(8, bw / 3), gy = std::min(8, bh / 3);
    if (gx < 2 || gy < 2) return -1.f;
    const int n = gx * gy;
    float a[64], b[64];
    double ma = 0, mb = 0;
    for (int cy = 0; cy < gy; cy++)
    {
        for (int cx = 0; cx < gx; cx++)
        {
            int x0 = bx + bw * cx / gx, x1 = bx + bw * (cx + 1) / gx;
            int y0 = by + bh * cy / gy, y1 = by + bh * (cy + 1) / gy;
            int sx = std::max(1, (x1 - x0) / 8), sy = std::max(1, (y1 - y0) / 8);
            long sa = 0, sb = 0, cnt = 0;
            for (int y = y0; y < y1; y += sy)
            {
                const unsigned char* pc = cur + ((size_t)y * w + x0) * 3;
                const unsigned char* pr = ref + ((size_t)y * w + x0) * 3;
                for (int x = x0; x < x1; x += sx, pc += 3 * sx, pr += 3 * sx)
                {
                    sa += (pc[0] * 77 + pc[1] * 150 + pc[2] * 29) >> 8;
                    sb += (pr[0] * 77 + pr[1] * 150 + pr[2] * 29) >> 8;
                    cnt++;
                }
            }
            a[cy * gx + cx] = cnt ? (float)sa / cnt : 0.f;
            b[cy * gx + cx] = cnt ? (float)sb / cnt : 0.f;
            ma += a[cy * gx + cx]; mb += b[cy * gx + cx];
        }
    }
    ma /= n; mb /= n;
    double va = 0, vb = 0;
    for (int i = 0; i < n; i++) { va += (a[i] - ma) * (a[i] - ma); vb += (b[i] - mb) * (b[i] - mb); }
    float sa = std::max(6.f, (float)sqrt(va / n)), sb = std::max(6.f, (float)sqrt(vb / n));
    float k = std::max(0.5f, std::min(2.f, sa / sb));
    int changed = 0;
    for (int i = 0; i < n; i++)
    {
        float r = (float)((b[i] - mb) * k + ma);
        if (fabsf(a[i] - r) > 18.f) changed++;
    }
    return (float)changed / n;
}

static void json_str(const char* s)
{
    putchar('"');
    for (; *s; s++)
    {
        unsigned char ch = (unsigned char)*s;
        if (ch == '"' || ch == '\\') { putchar('\\'); putchar(ch); }
        else if (ch < 0x20) printf("\\u%04x", ch);
        else putchar(ch);
    }
    putchar('"');
}

static int fail(const char* msg)
{
    printf("{\"ok\":0,\"error\":");
    json_str(msg);
    printf("}\n");
    return 1;
}

int main(int argc, char** argv)
{
    std::string model_dir = ".";
    float thr = 0.40f;
    int tiles = 2;    // 0 off, 1 on, 2 auto
    int threads = 0;
    bool selftest = false;
    std::string ref_file;
    std::vector<std::string> files;

    for (int i = 1; i < argc; i++)
    {
        std::string a = argv[i];
        if (a == "--model" && i + 1 < argc) model_dir = argv[++i];
        else if (a == "--threshold" && i + 1 < argc) thr = (float)atof(argv[++i]);
        else if (a == "--threads" && i + 1 < argc) threads = atoi(argv[++i]);
        else if (a == "--ref" && i + 1 < argc) ref_file = argv[++i];
        else if (a == "--tiles" && i + 1 < argc)
        {
            std::string v = argv[++i];
            tiles = v == "on" ? 1 : v == "off" ? 0 : 2;
        }
        else if (a == "--selftest") selftest = true;
        else if (a == "--version") { printf("i2l-detect 2 (ncnn %s)\n", NCNN_VERSION_STRING); return 0; }
        else if (a.size() > 2 && a[0] == '-' && a[1] == '-') return fail("unknown option");
        else files.push_back(a);
    }
    if (thr < 0.05f) thr = 0.05f;
    if (thr > 0.99f) thr = 0.99f;
    if (!selftest && files.empty()) return fail("no image given");

    ncnn::Net net;
    net.opt.use_vulkan_compute = false;
    net.opt.lightmode = true;
    // The library is built without OpenMP, so one analysis uses one CPU core and
    // leaves the others to LoxBerry.
    net.opt.num_threads = threads > 0 ? threads : 1;
    double t0 = now_ms();
    if (net.load_param((model_dir + "/nanodet_m.param").c_str())) return fail("cannot load nanodet_m.param");
    if (net.load_model((model_dir + "/nanodet_m.bin").c_str())) return fail("cannot load nanodet_m.bin");
    double t_load = now_ms() - t0;

    if (selftest)
    {
        // A flat grey frame: proves that the binary runs on this CPU and that the
        // model loads, and gives the time of one full analysis.
        const int w = 1920, h = 1080;
        std::vector<unsigned char> img((size_t)w * h * 3, 96);
        std::vector<Object> objs;
        int regions = 0;
        double t1 = now_ms();
        if (detect_image(net, img.data(), w, h, thr, 1, objs, regions)) return fail("inference failed");
        printf("{\"ok\":1,\"selftest\":1,\"load_ms\":%d,\"ms\":%d,\"regions\":%d,\"threads\":%d,\"objects\":%d}\n",
               (int)t_load, (int)(now_ms() - t1), regions, net.opt.num_threads, (int)objs.size());
        return 0;
    }

    // Reference image (optional). An unreadable one is not an error: the objects
    // are then reported without a change value.
    int rw = 0, rh = 0, rch = 0;
    unsigned char* ref = ref_file.empty() ? 0 : stbi_load(ref_file.c_str(), &rw, &rh, &rch, 3);

    float best[3] = {0.f, 0.f, 0.f};    // person, vehicle, animal
    printf("{\"ok\":1,\"load_ms\":%d,\"threads\":%d,\"ref\":%d,\"images\":[", (int)t_load, net.opt.num_threads, ref ? 1 : 0);
    for (size_t f = 0; f < files.size(); f++)
    {
        if (f) putchar(',');
        printf("{\"file\":");
        json_str(files[f].c_str());
        int w = 0, h = 0, ch = 0;
        unsigned char* rgb = stbi_load(files[f].c_str(), &w, &h, &ch, 3);
        if (!rgb || w < 32 || h < 32)
        {
            printf(",\"ok\":0,\"error\":");
            json_str(rgb ? "image too small" : (stbi_failure_reason() ? stbi_failure_reason() : "cannot read image"));
            putchar('}');
            if (rgb) stbi_image_free(rgb);
            continue;
        }
        std::vector<Object> objs;
        int regions = 0;
        double t1 = now_ms();
        int rc = detect_image(net, rgb, w, h, thr, tiles, objs, regions);
        bool cmp = !rc && ref && rw == w && rh == h;
        if (cmp)
        {
            for (size_t i = 0; i < objs.size(); i++) objs[i].change = box_change(rgb, ref, w, h, objs[i]);
        }
        stbi_image_free(rgb);
        if (rc) { printf(",\"ok\":0,\"error\":\"inference failed\"}"); continue; }
        printf(",\"ok\":1,\"w\":%d,\"h\":%d,\"ms\":%d,\"regions\":%d,\"compared\":%d,\"objects\":[", w, h, (int)(now_ms() - t1), regions, cmp ? 1 : 0);
        for (size_t i = 0; i < objs.size(); i++)
        {
            const Object& o = objs[i];
            const char* g = group_of(o.label);
            int gi = !strcmp(g, "person") ? 0 : !strcmp(g, "vehicle") ? 1 : 2;
            best[gi] = std::max(best[gi], o.prob);
            if (i) putchar(',');
            printf("{\"label\":\"%s\",\"group\":\"%s\",\"score\":%.3f,\"box\":[%d,%d,%d,%d]",
                   CLASS_NAMES[o.label], g, o.prob, (int)o.x0, (int)o.y0, (int)(o.x1 - o.x0), (int)(o.y1 - o.y0));
            if (o.change >= 0.f) printf(",\"change\":%.2f", o.change);
            putchar('}');
        }
        printf("]}");
    }
    printf("],\"person\":%.3f,\"vehicle\":%.3f,\"animal\":%.3f}\n", best[0], best[1], best[2]);
    if (ref) stbi_image_free(ref);
    return 0;
}

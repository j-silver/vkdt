// libraw backend: fills the same rawimage_t as rl_decode_file() does in
// rawloader-c/lib.rs, so main.c doesn't need to know who decoded the file.
#include "libraw/libraw.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static void
lr_deallocate(void *data, uint64_t size)
{
  free(data);
}

// libraw_unpack() returns success for corrupt data and only tells this callback.
static void
lr_data_error(void *data, const char *file, const INT64 offset)
{
  int *num_errors = data;
  (*num_errors)++;
}

// colour (0 1 2 : r g b) at absolute position in the raw buffer, borders included.
static inline int
lr_colour(libraw_data_t *lr, int row, int col)
{ // libraw counts from the top left of the visible area. 48 is a multiple of
  // both the bayer and the xtrans block size and keeps the argument positive.
  const int c = libraw_COLOR(lr,
      row + 48 - lr->sizes.top_margin  % 48,
      col + 48 - lr->sizes.left_margin % 48);
  return c == 3 ? 1 : c; // second green
}

// find offset to the canonical position of the colour filter array which the
// rest of the pipeline expects. returns non-zero if we don't support the cfa.
static int
lr_cfa_offset(libraw_data_t *lr, int *offx, int *offy)
{
  int ox = 0, oy = 0;
#define C(J,I) lr_colour(lr, J, I)
  if(lr->idata.filters == 9)
  { // xtrans, same logic as in rawloader-c/lib.rs:
    while(ox < 6 && C(0,ox) != 1) ox++; // find first green in same row
    if(C(0,ox+1) != 1 && C(0,ox+2) != 1)
    { // center of green x, need to go 2 down
      oy = 2;
      ox = (ox + 2) % 3;
    }
    if(C(oy+1,ox) == 1) oy++; // two greens above one another, need to go down one
    if(C(oy,ox+1) == 1)
    { // if x+1 is green, too, either x++ or x-=2 if x>=2
      if(ox >= 2) ox -= 2;
      else        ox++;
    }
    if(C(oy,ox+1) == 2)
    { // now at the beginning of a green 5-cross block. x+1 should be red and y+1 blue.
      if(ox < oy) ox += 3;
      else        oy += 3;
    }
  }
  else
  { // move to rggb
    if(lr->idata.filters != (lr->idata.filters & 0xff) * 0x01010101u) return 1; // not a 2x2 pattern
    if     (C(0,0) == 1 && C(0,1) == 0) ox = 1;
    else if(C(0,0) == 1 && C(0,1) == 2) oy = 1;
    else if(C(0,0) == 2) ox = oy = 1;
    if(C(oy,ox) != 0 || C(oy,ox+1) != 1 || C(oy+1,ox) != 1 || C(oy+1,ox+1) != 2) return 1;
  }
#undef C
  *offx = ox;
  *offy = oy;
  return 0;
}

// black level per colour channel, in the order r g b g
static void
lr_black(libraw_data_t *lr, float *black)
{
  const unsigned *cb = lr->color.cblack;
  double sum[4] = {0.0};
  int    cnt[4] = {0};
  // 48 is a multiple of the cfa block size, the pattern repeats every cb[4] x cb[5] pixels
  if(cb[4] && cb[5] && lr->idata.filters)
    for(int j=0;j<48;j++) for(int i=0;i<48;i++)
    {
      const int c = libraw_COLOR(lr, j, i) & 3;
      sum[c] += cb[6 + (j % cb[4]) * cb[5] + i % cb[5]];
      cnt[c] ++;
    }
  for(int k=0;k<4;k++)
    black[k] = lr->color.black + cb[k] + (cnt[k] ? sum[k] / cnt[k] : 0.0);
  if(lr->idata.filters > 9) // bayer has two greens, the pipeline only uses one value
    black[1] = black[3] = 0.5f * (black[1] + black[3]);
  else
    black[3] = black[1];
}

// matrix xyz to camera rgb, and the illuminant it is for (index as in main.c)
static void
lr_matrix(libraw_data_t *lr, rawimage_t *img)
{
  const float (*m)[3] = lr->color.cam_xyz; // built-in table, always d65
  img->illuminant = 4;
  if(m[0][0] == 0.0f && m[0][1] == 0.0f)
  { // not in the table, use what the dng brings, in order of preference:
    const int exif[] = { 21, 20, 23, 22, 17 }; // exif codes for d65 d55 d50 d75 a
    const int idx [] = {  4,  2,  1,  5,  0 };
    m = 0;
    for(int i=0;i<5&&!m;i++) for(int k=0;k<2&&!m;k++)
      if(lr->color.dng_color[k].illuminant == exif[i] &&
         lr->color.dng_color[k].colormatrix[0][0] != 0.0f)
      {
        m = lr->color.dng_color[k].colormatrix;
        img->illuminant = idx[i];
      }
  }
  if(!m) img->illuminant = 666; // don't know
  for(int j=0;j<3;j++) for(int i=0;i<3;i++)
    img->xyz_to_cam[j][i] = m ? m[j][i] : (i == j);
}

// box of useful pixels x y X Y, in absolute coordinates of the raw buffer
static void
lr_crop(libraw_data_t *lr, uint64_t *b)
{
  const libraw_image_sizes_t *s = &lr->sizes;
  const libraw_raw_inset_crop_t *c = s->raw_inset_crops;
  int x = s->left_margin, y = s->top_margin, w = s->width, h = s->height;
  if(c->cwidth && c->cheight && c->cwidth <= s->raw_width && c->cheight <= s->raw_height)
  { // the camera recommends a crop. sometimes we only know the size, then it's centered.
    x = c->cleft == 0xffff ? x + (w - c->cwidth )/2 : c->cleft;
    y = c->ctop  == 0xffff ? y + (h - c->cheight)/2 : c->ctop;
    w = c->cwidth;
    h = c->cheight;
  }
  b[0] = CLAMP(x,     0, s->raw_width);
  b[1] = CLAMP(y,     0, s->raw_height);
  b[2] = CLAMP(x + w, 0, s->raw_width);
  b[3] = CLAMP(y + h, 0, s->raw_height);
}

// copy pixels to a compact buffer. returns the number of uint16_t or 0 on failure.
static uint64_t
lr_copy_pixels(libraw_data_t *lr, rawimage_t *img)
{
  const uint8_t *src = 0;
  int icpp = 0; // colour channels in input
  if     (lr->rawdata.raw_image)    { src = (uint8_t*)lr->rawdata.raw_image;    icpp = 1; }
  else if(lr->rawdata.color3_image) { src = (uint8_t*)lr->rawdata.color3_image; icpp = 3; }
  else if(lr->rawdata.color4_image) { src = (uint8_t*)lr->rawdata.color4_image; icpp = 4; }
  else return 0; // floating point data that was not converted
  if(icpp > 1 && lr->idata.colors != 3) return 0;
  const int cpp = icpp == 1 ? 1 : 3;
  const uint64_t wd = lr->sizes.raw_width, ht = lr->sizes.raw_height;
  const uint64_t len = wd * ht * cpp;
  uint16_t *dst = malloc(sizeof(uint16_t) * len);
  if(!dst) return 0;
  for(uint64_t j=0;j<ht;j++)
  {
    const uint16_t *in = (const uint16_t *)(src + j * lr->sizes.raw_pitch);
    uint16_t *out = dst + j * wd * cpp;
    if(icpp == cpp) memcpy(out, in, sizeof(uint16_t) * wd * cpp);
    else for(uint64_t i=0;i<wd;i++) for(int k=0;k<3;k++) out[3*i+k] = in[4*i+k];
  }
  img->data      = dst;
  img->data_type = 0;
  img->cpp       = cpp;
  img->width     = img->stride = wd;
  img->height    = ht;
  return len;
}

static uint64_t
lr_convert(libraw_data_t *lr, rawimage_t *img)
{
  // refuse what the pipeline can't process (four colours, cmyg, ..)
  const int mono = lr->idata.colors == 1;
  if(!mono && (lr->idata.colors != 3 || strncmp(lr->idata.cdesc, "RGB", 3))) return 0;
  if(!lr->color.maximum) return 0;

  int ox = 0, oy = 0;
  const int cfa = !mono && lr->idata.filters && lr->rawdata.raw_image;
  if(!mono && !cfa && lr->rawdata.raw_image) return 0; // one channel, but we don't know which
  if(cfa && lr_cfa_offset(lr, &ox, &oy)) return 0;

  snprintf(img->maker,       sizeof(img->maker),       "%.31s", lr->idata.make);
  snprintf(img->model,       sizeof(img->model),       "%.31s", lr->idata.model);
  snprintf(img->clean_maker, sizeof(img->clean_maker), "%.31s", lr->idata.normalized_make);
  snprintf(img->clean_model, sizeof(img->clean_model), "%.31s", lr->idata.normalized_model);

  img->iso          = lr->other.iso_speed;
  img->exposure     = lr->other.shutter;
  img->aperture     = lr->other.aperture;
  img->focal_length = lr->other.focal_len;
  struct tm tm;
  if(lr->other.timestamp > 0 && localtime_r(&lr->other.timestamp, &tm))
    strftime(img->datetime, sizeof(img->datetime), "%Y:%m:%d %H:%M:%S", &tm);
  // libraw stores bits (1 mirror x, 2 mirror y, 4 transpose), we want the exif orientation:
  const int orientation[] = { 1, 2, 4, 3, 5, 8, 6, 7 };
  img->orientation = orientation[lr->sizes.flip & 7];
  // the 40d writes an invalid orientation which libraw takes for rotated. the
  // makernotes have the real one, but libraw ignores them if they say horizontal.
  if(lr->idata.maker_index == LIBRAW_CAMERAMAKER_Canon &&
     lr->lens.makernotes.CamID == 0x80000190 && // eos 40d
     !lr->makernotes.canon.MakernotesFlip)
    img->orientation = 1;

  lr_black(lr, img->blacklevels);
  // as shot, or else daylight if the file doesn't say
  const float *wb = lr->color.cam_mul[0] > 0.0f && lr->color.cam_mul[1] > 0.0f ?
    lr->color.cam_mul : lr->color.pre_mul;
  for(int k=0;k<4;k++)
  {
    img->whitelevels[k] = lr->color.maximum;
    img->wb_coeffs[k]   = wb[k] > 0.0f ? wb[k] : wb[1] > 0.0f ? wb[1] : 1.0f;
  }
  lr_matrix(lr, img);
  lr_crop(lr, img->crop_aabb);

  const uint64_t len = lr_copy_pixels(lr, img);
  if(!len) return 0;

  if(cfa)
  { // account for the pixel shift due to an offset filter, and round to full
    // blocks. unfortunately need the full 6x6 block for xtrans.
    const int block    = lr->idata.filters == 9 ? 3 : 2;
    const int bigblock = lr->idata.filters == 9 ? 6 : 2;
    uint64_t *b = img->crop_aabb; // is relative to the buffer we emit
    b[2] -= ox;
    b[3] -= oy;
    b[0] = ((b[0] + bigblock - 1) / bigblock) * bigblock;
    b[1] = ((b[1] + bigblock - 1) / bigblock) * bigblock;
    b[2] = (b[2] / block) * block;
    b[3] = (b[3] / block) * block;
    img->width     = ((img->width  - ox) / block) * block;
    img->height    = ((img->height - oy) / block) * block;
    img->cfa_off_x = ox;
    img->cfa_off_y = oy;
    img->filters   = lr->idata.filters == 9 ? 9 : 0x49494949; // xtrans or bayer
  }

  for(int i=0;i<3;i++)
  { // main.c will decode these and free the copy
    const libraw_dng_rawopcode_t *op = lr->color.dng_levels.rawopcodes + i;
    if(!op->data || op->len <= 4) continue;
    if(!(img->dng_opcode_lists[i] = malloc(op->len))) continue;
    memcpy(img->dng_opcode_lists[i], op->data, op->len);
    img->dng_opcode_lists_len[i] = op->len;
  }
  return len;
}

// returns the size of the buffer or 0 if libraw can't read this file.
static uint64_t
lr_decode_file(const char *filename, rawimage_t *img)
{
  uint64_t len = 0;
  int num_errors = 0;
  libraw_data_t *lr = 0;
  void *map = MAP_FAILED;
  struct stat st;
  // map the whole file: darktable saw corrupt images when decoding from a file
  // stream in several threads.
  int fd = open(filename, O_RDONLY);
  if(fd < 0) return 0;
  if(!fstat(fd, &st) && st.st_size > 0)
    map = mmap(0, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if(map == MAP_FAILED) return 0;

  if(!(lr = libraw_init(0))) goto done;
  libraw_set_dataerror_handler(lr, lr_data_error, &num_errors);
  int err = libraw_open_buffer(lr, map, st.st_size);
  if(!err) err = libraw_unpack(lr);
  if(err)
    dt_log(s_log_pipe, "[i-raw] libraw: %s: %s", filename, libraw_strerror(err));
  else if(num_errors)
    dt_log(s_log_err, "[i-raw] libraw: %s: corrupt data", filename);
  else if(!(len = lr_convert(lr, img)))
    dt_log(s_log_pipe, "[i-raw] libraw: %s: unsupported image layout", filename);
done:
  if(lr) libraw_close(lr);
  munmap(map, st.st_size);
  return len;
}

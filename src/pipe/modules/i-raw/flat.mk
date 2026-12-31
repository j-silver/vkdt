# use rawspeed
ifeq ($(VKDT_USE_RAWINPUT),1)
RS_COMMIT=2baa3a2
RAWSPEED_I=pipe/modules/i-raw/rawspeed-$(RS_COMMIT)
RAWSPEED_L=$(RAWSPEED_I)/build
MOD_CFLAGS=-std=c++20 -Wall -I$(RAWSPEED_I)/src/librawspeed/ -I$(RAWSPEED_L)/src/ -I$(RAWSPEED_I)/src/external/ $(VKDT_PUGIXML_CFLAGS) $(VKDT_JPEG_CFLAGS)
MOD_LDFLAGS=-L$(RAWSPEED_L) -lrawspeed -lz $(VKDT_PUGIXML_LDFLAGS) $(VKDT_JPEG_LDFLAGS)

pipe/modules/i-raw/libi-raw.so: $(RAWSPEED_L)/librawspeed.a

ifeq ($(CXX),clang++)
MOD_LDFLAGS+=-fopenmp=libomp
endif
ifeq ($(CXX),g++)
MOD_LDFLAGS+=-lgomp
endif


$(RAWSPEED_L)/Makefile: $(RAWSPEED_I)/CMakeLists.txt
	mkdir -p $(RAWSPEED_L)
ifeq ($(RAWSPEED_PACKAGE_BUILD),0)
	cd $(RAWSPEED_L); $(CMAKE) .. -G "Unix Makefiles" -DBUILD_TESTING=0 -DCMAKE_BUILD_TYPE=release -DRAWSPEED_ENABLE_WERROR=OFF -DRAWSPEED_ENABLE_LTO=off -DRAWSPEED_ENABLE_DEBUG_INFO=off -DBUILD_BENCHMARKING=off -DBUILD_FUZZERS=off -DBUILD_TOOLS=off
else
	cd $(RAWSPEED_L); $(CMAKE) .. -G "Unix Makefiles" -DBUILD_TESTING=0 -DCMAKE_BUILD_TYPE=release -DRAWSPEED_ENABLE_WERROR=OFF -DRAWSPEED_ENABLE_LTO=off -DRAWSPEED_ENABLE_DEBUG_INFO=off -DBUILD_BENCHMARKING=off -DBUILD_FUZZERS=off -DBUILD_TOOLS=off -DBINARY_PACKAGE_BUILD=on
endif

$(RAWSPEED_L)/librawspeed.a: $(RAWSPEED_L)/Makefile
	cp $(RAWSPEED_I)/data/cameras.xml ../bin/data
	$(MAKE) -C $(RAWSPEED_L)
	strip -S $(RAWSPEED_L)/librawspeed.a

$(RAWSPEED_I)/CMakeLists.txt:
	rm -rf pipe/modules/i-raw/rawspeed-*
	git clone https://github.com/darktable-org/rawspeed.git --branch develop --single-branch $(RAWSPEED_I)
	cd $(RAWSPEED_I); git reset --hard $(RS_COMMIT)

ifeq ($(VKDT_USE_EXIV2),1)
MOD_CFLAGS+=$(VKDT_EXIV2_CFLAGS) -DVKDT_USE_EXIV2=1
MOD_LDFLAGS+=$(VKDT_EXIV2_LDFLAGS)
pipe/modules/i-raw/libi-raw.so:pipe/modules/i-raw/exif.h
endif
# TODO: cache a hash to the checkout revision and test against what we want
endif # end rawspeed

# use rawloader, either on its own (2) or as fallback for libraw (3)
ifneq ($(filter 2 3,$(VKDT_USE_RAWINPUT)),)
# this takes ages to determine for incremental builds/when changing
# branches. thus, hardcode to whatever the 'eval' line here would output:
# RUST_LDFLAGS=$(eval RUST_LDFLAGS := $$(shell cd pipe/modules/i-raw/rawloader-c; cargo rustc -- --print native-static-libs 2>&1 | grep native-static-libs | cut -d: -f3))$(RUST_LDFLAGS)
ifeq ($(OS),Windows_NT)
RUST_LDFLAGS=-lkernel32 -lntdll -luserenv -lws2_32 -ldbghelp -lsynchronization
else
ifeq ($(shell uname),Darwin)
RUST_LDFLAGS=-liconv -framework CoreFoundation -lSystem -lc -lm
else
RUST_LDFLAGS=-ldl -lgcc_s -lutil -lrt -lpthread -lm -ldl -lc
endif
endif
MOD_LDFLAGS=pipe/modules/i-raw/rawloader-c/target/release/librawloader.a -lm
MOD_LDFLAGS+=$(RUST_LDFLAGS)
MOD_CFLAGS=-Ipipe/modules/i-raw/rawloader-c
pipe/modules/i-raw/libi-raw.so: pipe/modules/i-raw/rawloader-c/target/release/librawloader.a

pipe/modules/i-raw/rawloader-c/target/release/librawloader.a: pipe/modules/i-raw/rawloader-c/lib.rs pipe/modules/i-raw/rawloader-c/Cargo.toml 
	echo $(RUST_LDFLAGS)
	cd pipe/modules/i-raw/rawloader-c; cargo build --release
	touch pipe/modules/i-raw/rawloader-c/target/release/librawloader.a
endif

# additionally use libraw, rawloader will only see the files libraw can't read.
ifeq ($(VKDT_USE_RAWINPUT),3)
# need a snapshot after 202611 for nikon he/he*, this is not in a release yet.
LIBRAW_COMMIT=b2065d2
LIBRAW_I=pipe/modules/i-raw/libraw-$(LIBRAW_COMMIT)
LIBRAW_CFLAGS=$(OPT_CFLAGS) -w -fPIC -fvisibility=hidden -I. -DUSE_ZLIB -DUSE_JPEG -DUSE_JPEG8 $(VKDT_JPEG_CFLAGS)
MOD_CFLAGS+=-DVKDT_USE_LIBRAW=1 -I$(LIBRAW_I)
# important: libraw_r is the thread safe version. the other one yields corrupt images
# if more than one is loaded at the same time, for instance when creating thumbnails.
MOD_LDFLAGS+=$(LIBRAW_I)/lib/libraw_r.a $(VKDT_JPEG_LDFLAGS) -lz

# openmp is optional, but nikon he* is about eight times slower without.
ifeq ($(shell uname),Darwin)
MOD_LDFLAGS+=-lc++
# apple clang comes without the runtime, link the static one from homebrew:
LIBRAW_OMP:=$(shell brew --prefix libomp 2>/dev/null)
ifneq ($(wildcard $(LIBRAW_OMP)/lib/libomp.a),)
LIBRAW_CFLAGS+=-Xpreprocessor -fopenmp -I$(LIBRAW_OMP)/include
MOD_LDFLAGS+=$(LIBRAW_OMP)/lib/libomp.a
endif
else
MOD_LDFLAGS+=-lstdc++
# clang needs libomp-dev, gcc brings its own. see if we can link it:
LIBRAW_OMP:=$(shell echo 'int main(){return omp_get_max_threads();}' | $(CXX) -fopenmp -include omp.h -x c++ - -o /dev/null 2>/dev/null && echo 1)
ifeq ($(LIBRAW_OMP),1)
LIBRAW_CFLAGS+=-fopenmp
MOD_LDFLAGS+=-fopenmp
endif
endif

pipe/modules/i-raw/libi-raw.so: pipe/modules/i-raw/load_libraw.c $(LIBRAW_I)/lib/libraw_r.a

$(LIBRAW_I)/lib/libraw_r.a: $(LIBRAW_I)/Makefile.dist
	$(MAKE) -C $(LIBRAW_I) -f Makefile.dist CC="$(CC)" CXX="$(CXX)" CFLAGS="$(LIBRAW_CFLAGS)" lib/libraw_r.a

$(LIBRAW_I)/Makefile.dist:
	rm -rf pipe/modules/i-raw/libraw-*
	git clone https://github.com/LibRaw/LibRaw.git --branch master --single-branch $(LIBRAW_I)
	cd $(LIBRAW_I); git reset --hard $(LIBRAW_COMMIT)
endif

pipe/modules/i-raw/libi-raw.so:pipe/modules/i-raw/dng_opcode_decode.c

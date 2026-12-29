cmake_minimum_required(VERSION 3.16)
project(clipmp4 C)

# A static library the client carries inside itself: no player installs a codec.
set(CMAKE_C_STANDARD 99)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

set(CLIPMP4_AAC_SOURCES
    vo-aacenc/common/cmnMemory.c
    vo-aacenc/aacenc/basic_op/basicop2.c
    vo-aacenc/aacenc/basic_op/oper_32b.c
    vo-aacenc/aacenc/src/aac_rom.c
    vo-aacenc/aacenc/src/aacenc.c
    vo-aacenc/aacenc/src/aacenc_core.c
    vo-aacenc/aacenc/src/adj_thr.c
    vo-aacenc/aacenc/src/band_nrg.c
    vo-aacenc/aacenc/src/bit_cnt.c
    vo-aacenc/aacenc/src/bitbuffer.c
    vo-aacenc/aacenc/src/bitenc.c
    vo-aacenc/aacenc/src/block_switch.c
    vo-aacenc/aacenc/src/channel_map.c
    vo-aacenc/aacenc/src/dyn_bits.c
    vo-aacenc/aacenc/src/grp_data.c
    vo-aacenc/aacenc/src/interface.c
    vo-aacenc/aacenc/src/line_pe.c
    vo-aacenc/aacenc/src/memalign.c
    vo-aacenc/aacenc/src/ms_stereo.c
    vo-aacenc/aacenc/src/pre_echo_control.c
    vo-aacenc/aacenc/src/psy_configuration.c
    vo-aacenc/aacenc/src/psy_main.c
    vo-aacenc/aacenc/src/qc_main.c
    vo-aacenc/aacenc/src/quantize.c
    vo-aacenc/aacenc/src/sf_estim.c
    vo-aacenc/aacenc/src/spreading.c
    vo-aacenc/aacenc/src/stat_bits.c
    vo-aacenc/aacenc/src/tns.c
    vo-aacenc/aacenc/src/transform.c
)

add_library(clipmp4 STATIC
    clipmp4.c
    minih264_impl.c
    minimp4_impl.c
    ${CLIPMP4_AAC_SOURCES}
)

target_include_directories(clipmp4 PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/minih264
    ${CMAKE_CURRENT_SOURCE_DIR}/minimp4
    ${CMAKE_CURRENT_SOURCE_DIR}/vo-aacenc
    ${CMAKE_CURRENT_SOURCE_DIR}/vo-aacenc/common/include
    ${CMAKE_CURRENT_SOURCE_DIR}/vo-aacenc/aacenc/inc
    ${CMAKE_CURRENT_SOURCE_DIR}/vo-aacenc/aacenc/basic_op
)

target_compile_definitions(clipmp4 PRIVATE
    H264E_MAX_THREADS=0
    H264E_SVC_API=1
    __unused=
)

if(MSVC)
    target_compile_options(clipmp4 PRIVATE /O2 /Gy)
else()
    target_compile_options(clipmp4 PRIVATE -O2 -fPIC)
    # minih264's transform and math use libm; the client links it with its other C libraries.
    if(UNIX AND NOT APPLE)
        target_link_libraries(clipmp4 PUBLIC m)
    endif()
endif()

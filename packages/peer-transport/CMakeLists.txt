cmake_minimum_required(VERSION 3.28)
project(termrelay_peer_transport LANGUAGES CXX)

include(FetchContent)
set(NO_MEDIA ON)
set(NO_WEBSOCKET ON)
set(NO_EXAMPLES ON)
set(NO_TESTS ON)
set(BUILD_SHARED_LIBS OFF)
set(BUILD_SHARED_DEPS_LIBS OFF)
FetchContent_Declare(termrelay_datachannel
    GIT_REPOSITORY https://github.com/paullouisageneau/libdatachannel.git
    GIT_TAG v0.24.3
    GIT_SHALLOW TRUE
    GIT_SUBMODULES deps/plog deps/usrsctp deps/libjuice
    EXCLUDE_FROM_ALL)
FetchContent_MakeAvailable(termrelay_datachannel)

add_library(termrelay_peer_channel STATIC peer_channel.cpp)
target_include_directories(termrelay_peer_channel PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_features(termrelay_peer_channel PUBLIC cxx_std_17)
target_link_libraries(termrelay_peer_channel PRIVATE LibDataChannel::LibDataChannelStatic)

add_executable(termrelay-peer peer_helper.cpp)
target_link_libraries(termrelay-peer PRIVATE termrelay_peer_channel)

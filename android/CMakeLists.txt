project(bbaudio)
cmake_minimum_required(VERSION 3.9.0)

set(CMAKE_CXX_STANDARD 20)

add_library(bbaudio SHARED src/main/cpp/cpp-adapter.cpp)

include(${CMAKE_SOURCE_DIR}/../nitrogen/generated/android/bbaudio+autolinking.cmake)

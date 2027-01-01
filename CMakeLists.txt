cmake_minimum_required(VERSION 3.18)

project(search_ETH_CUDA LANGUAGES CXX CUDA)

add_executable(search_ETH src/search_ETH.cu)
set_target_properties(search_ETH PROPERTIES
    CUDA_STANDARD 14
    CUDA_STANDARD_REQUIRED YES
    CXX_STANDARD 14
    CXX_STANDARD_REQUIRED YES
)


cmake_minimum_required(VERSION 3.18)

project(search_ETH_CUDA LANGUAGES CXX CUDA)
include(GNUInstallDirs)

add_executable(search_ETH_cli src/search_ETH.cu)
set_target_properties(search_ETH_cli PROPERTIES
    CUDA_STANDARD 14
    CUDA_STANDARD_REQUIRED YES
    CXX_STANDARD 14
    CXX_STANDARD_REQUIRED YES
)

find_package(wxWidgets REQUIRED COMPONENTS core base)
include(${wxWidgets_USE_FILE})

add_executable(search_ETH WIN32 src/search_ETH_gui.cpp)
set_target_properties(search_ETH PROPERTIES
    CXX_STANDARD 14
    CXX_STANDARD_REQUIRED YES
)
target_link_libraries(search_ETH PRIVATE ${wxWidgets_LIBRARIES})
add_dependencies(search_ETH search_ETH_cli)

configure_file(Search_ETH.png Search_ETH.png COPYONLY)

install(TARGETS search_ETH search_ETH_cli
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
)
install(FILES search_ETH.desktop
    DESTINATION ${CMAKE_INSTALL_DATADIR}/applications
)
install(FILES Search_ETH.png
    DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/256x256/apps
    RENAME search_ETH.png
)


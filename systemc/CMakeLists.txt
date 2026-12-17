cmake_minimum_required(VERSION 3.18.4)
project(vp_same_firmware_systemc CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# SystemC (Accellera) from SYSTEMC_HOME, e.g. $(brew --prefix systemc) or /usr.
set(SYSTEMC_HOME "/usr" CACHE PATH "SystemC install prefix")
find_library(systemc_library NAMES systemc PATHS ${SYSTEMC_HOME}/lib ${SYSTEMC_HOME}/lib64
             ${SYSTEMC_HOME}/lib/x86_64-linux-gnu REQUIRED)
find_path(systemc_include systemc.h PATHS ${SYSTEMC_HOME}/include REQUIRED)
add_library(systemc UNKNOWN IMPORTED)
set_target_properties(systemc PROPERTIES IMPORTED_LOCATION "${systemc_library}"
                      INTERFACE_INCLUDE_DIRECTORIES "${systemc_include}")

add_library(mvu_model STATIC mvu.cpp)
target_include_directories(mvu_model PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_compile_options(mvu_model PRIVATE -Wall -Wextra)
target_link_libraries(mvu_model PUBLIC systemc)

add_executable(mvu_standalone standalone_main.cpp)
target_link_libraries(mvu_standalone PRIVATE mvu_model)

# renode_bridge ships with Renode (plugins/SystemCModule in the portable package).
if(DEFINED USER_RENODE_DIR AND EXISTS ${USER_RENODE_DIR}/plugins/SystemCModule)
  add_subdirectory(${USER_RENODE_DIR}/plugins/SystemCModule ${CMAKE_BINARY_DIR}/SystemCModule)
  add_executable(mvu_renode renode_main.cpp)
  target_link_libraries(mvu_renode PRIVATE mvu_model renode_bridge)
else()
  message(WARNING "USER_RENODE_DIR not set or has no plugins/SystemCModule: skipping mvu_renode")
endif()

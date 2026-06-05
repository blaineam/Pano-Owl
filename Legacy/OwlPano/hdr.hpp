//
//  hdr.hpp
//  OwlPano
//
//  Created by Blaine Miller on 9/11/22.
//  Copyright © 2022 ellipsis.com. All rights reserved.
//

#ifndef hdr_hpp
#define hdr_hpp


#include <opencv2/photo.hpp>
#include "opencv2/imgcodecs.hpp"
#include <opencv2/highgui.hpp>
#include <opencv2/photo.hpp>
#include <vector>
#include <iostream>
#include <fstream>


#include <stdio.h>


cv::Mat merge (std::vector <cv::Mat> & images, std::vector <float> & times, std::string filePath);

#endif /* hdr_hpp */

//
//  CVWrapper.h
//  CVOpenTemplate
//
//  Created by Washe on 02/01/2013.
//  Copyright (c) 2013 foundry. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface CVWrapper : NSObject

+ (nullable UIImage*) process:(NSArray<UIImage*>*)images error:(NSError**)error;

+ (nullable UIImage*) hdr:(NSArray<UIImage*>*)images times:(NSArray<NSNumber*>*)times;

+ (bool) crop: (const UIImage*)src andResult:(UIImage**) result;

@end
NS_ASSUME_NONNULL_END

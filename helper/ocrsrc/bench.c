#include <stdio.h>
#include <stdlib.h>
#include <time.h>
typedef struct ocr_simple_t ocr_simple_t;
ocr_simple_t *ocr_simple_create(const char*,const char*,const char*);
char *ocr_simple_run(ocr_simple_t*,const char*);
void ocr_simple_free(char*);
void ocr_simple_destroy(ocr_simple_t*);
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
int main(int c,char**v){
  if(c<5){printf("usage: bench det rec dict img [n]\n");return 1;}
  int n = c>5?atoi(v[5]):3;
  double t0=now();
  ocr_simple_t*h=ocr_simple_create(v[1],v[2],v[3]);
  double t1=now();
  if(!h){printf("create failed\n");return 1;}
  printf("create(含模型加载): %.3fs\n",t1-t0);
  for(int i=0;i<n;i++){
    double a=now();
    char*s=ocr_simple_run(h,v[4]);
    double b=now();
    printf("run#%d: %.3fs  %s\n",i+1,b-a,s?s:"(null)");
    ocr_simple_free(s);
  }
  ocr_simple_destroy(h);
  return 0;}

// SPDX-License-Identifier: MIT
const pancakeSource =
    '{"title":"Тонкие блинчики как в ларьке","servings":4,"time":"30 мин","ingredients":[{"qty":2,"name":"яйца"},{"qty":500,"unit":"мл","name":"молоко (тёплое)"},{"qty":200,"name":"мука"},{"qty":0.5,"unit":"ч. л.","name":"соль"}],"steps":["Взбейте яйца с сахаром и солью венчиком.","Жарьте 40-60 секунд до золотистого края."]}';
const pancakeAlias = '```recipe\n$pancakeSource\n```';
final pancakeUi = '```ui\n{"type":"recipe",${pancakeSource.substring(1)}\n```';
